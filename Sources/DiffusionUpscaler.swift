import CoreML
import UIKit

/// One-step diffusion upscaling (AdcSR). Unlike the other models it invents new texture.
///
/// The model is too big to hold in memory at once, so it comes in six pieces. A batch of tiles
/// goes through one piece at a time, and only that piece is loaded.
enum DiffusionUpscaler {
    private static let tile = 128
    private static let step = 96       // 32 pixels of overlap, blended together
    private static let batch = 8
    /// Larger pictures are shrunk to this first, to keep the time reasonable.
    static let maxInputSide = 1280

    /// What each piece reads.
    private static let needs: [[String]] = [
        ["lr"], ["s6"], ["s9", "s10", "s11"], ["m", "s6", "s7", "s8"],
        ["u", "s0", "s1", "s2", "s3", "s4", "s5"], ["f"],
    ]

    static func inputSize(_ original: CGSize) -> CGSize {
        let ratio = min(Double(maxInputSide) / Double(max(original.width, original.height, 1)), 1)
        return CGSize(width: (original.width * ratio).rounded(), height: (original.height * ratio).rounded())
    }

    private static func positions(_ length: Int) -> [Int] {
        var result = [0]
        while result[result.count - 1] + tile < length {
            result.append(min(result[result.count - 1] + step, length - tile))
        }
        return result
    }

    private static func loadPiece(_ number: Int) throws -> MLModel {
        guard let url = Bundle.main.url(forResource: "Diffusion\(number)", withExtension: "mlmodelc") else {
            throw UpscaleError.missingModel
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndGPU
        configuration.allowLowPrecisionAccumulationOnGPU = false
        return try MLModel(contentsOf: url, configuration: configuration)
    }

    /// Call off the main thread. `scale` is 2 or 4.
    static func upscale(_ url: URL, scale: Int, progress: @Sendable (Double) -> Void) throws -> CGImage {
        guard let original = Upscaler.pixelSize(of: url),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw UpscaleError.unreadable }
        let wanted = inputSize(original)
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(wanted.width, wanted.height)),
        ] as CFDictionary) else { throw UpscaleError.unreadable }

        let width = image.width, height = image.height
        let wide = width * 4, high = height * 4
        let space = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bgr = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let input = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: space, bitmapInfo: bgr),
              let output = CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8,
                                     bytesPerRow: wide * 4, space: space, bitmapInfo: bgr),
              let inputData = input.data, let outputData = output.data
        else { throw UpscaleError.memory }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        input.setFillColor(CGColor(gray: 1, alpha: 1))
        input.fill(bounds)
        input.draw(image, in: bounds)
        let from = inputData.assumingMemoryBound(to: UInt8.self)
        let into = outputData.assumingMemoryBound(to: UInt8.self)

        let columns = positions(width), rows = positions(height)
        let places = rows.indices.flatMap { row in columns.indices.map { (column: $0, row: row) } }
        let total = Double(places.count * needs.count)
        var done = 0

        for start in stride(from: 0, to: places.count, by: batch) {
            let group = Array(places[start..<min(start + batch, places.count)])
            var values = try group.map { place in
                ["lr": try tensor(from, width: width, height: height,
                                  x: columns[place.column], y: rows[place.row])]
            }
            for number in needs.indices {
                try Task.checkCancellation()
                try autoreleasepool {
                    let model = try loadPiece(number)
                    let later = Set(needs.dropFirst(number + 1).flatMap { $0 })
                    for i in group.indices {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            var feed: [String: MLFeatureValue] = [:]
                            for name in needs[number] {
                                guard let value = values[i][name] else { throw UpscaleError.failed }
                                feed[name] = MLFeatureValue(multiArray: value)
                            }
                            let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: feed))
                            for name in result.featureNames {
                                values[i][String(name.dropFirst(4))] = result.featureValue(for: name)?.multiArrayValue
                            }
                            // Drop what no later piece needs.
                            values[i] = values[i].filter { later.contains($0.key) || $0.key == "sr" }
                        }
                        done += 1
                        progress(Double(done) / total)
                    }
                }
            }
            for (i, place) in group.enumerated() {
                guard let picture = values[i]["sr"] else { throw UpscaleError.failed }
                let x = columns[place.column], y = rows[place.row]
                let overlapX = place.column > 0 ? (columns[place.column - 1] + tile - x) * 4 : 0
                let overlapY = place.row > 0 ? (rows[place.row - 1] + tile - y) * 4 : 0
                blend(picture, into: into, wide: wide, high: high, x: x * 4, y: y * 4,
                      overlapX: overlapX, overlapY: overlapY)
            }
        }

        matchColor(from, count: width * height, into, count: wide * high)
        guard var result = output.makeImage() else { throw UpscaleError.memory }
        if scale == 2 {
            guard let half = CGContext(data: nil, width: wide / 2, height: high / 2, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: space, bitmapInfo: bgr)
            else { throw UpscaleError.memory }
            half.interpolationQuality = .high
            half.draw(result, in: CGRect(x: 0, y: 0, width: wide / 2, height: high / 2))
            guard let small = half.makeImage() else { throw UpscaleError.memory }
            result = small
        }
        return try Upscaler.restoringAlpha(result, from: image, space: space)
    }

    /// One tile as RGB from -1 to 1, repeating edge pixels if the picture is smaller than a tile.
    private static func tensor(
        _ pixels: UnsafeMutablePointer<UInt8>, width: Int, height: Int, x: Int, y: Int
    ) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: tile), NSNumber(value: tile)], dataType: .float32)
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            for row in 0..<tile {
                let line = min(y + row, height - 1) * width
                for column in 0..<tile {
                    let pixel = (line + min(x + column, width - 1)) * 4
                    for channel in 0..<3 {
                        // Memory is blue, green, red; the model wants red, green, blue.
                        buffer[channel * strides[1] + row * strides[2] + column * strides[3]]
                            = Float(pixels[pixel + 2 - channel]) / 127.5 - 1
                    }
                }
            }
        }
        return array
    }

    private static func blend(
        _ picture: MLMultiArray, into: UnsafeMutablePointer<UInt8>, wide: Int, high: Int,
        x: Int, y: Int, overlapX: Int, overlapY: Int
    ) {
        picture.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            let strides = picture.strides.map(\.intValue)
            for row in 0..<min(tile * 4, high - y) {
                let fadeY = row < overlapY ? Float(row + 1) / Float(overlapY + 1) : 1
                for column in 0..<min(tile * 4, wide - x) {
                    let fadeX = column < overlapX ? Float(column + 1) / Float(overlapX + 1) : 1
                    let weight = min(fadeX, fadeY)
                    let target = ((y + row) * wide + x + column) * 4
                    for channel in 0..<3 {
                        let value = buffer[channel * strides[1] + row * strides[2] + column * strides[3]]
                        var level = min(max((value + 1) * 127.5, 0), 255)
                        if !level.isFinite { level = 0 }
                        let old = Float(into[target + 2 - channel])
                        into[target + 2 - channel] = UInt8((old + (level - old) * weight).rounded())
                    }
                    into[target + 3] = 255
                }
            }
        }
    }

    /// Diffusion output drifts in color, so match each channel's average and spread to the original.
    private static func matchColor(
        _ source: UnsafeMutablePointer<UInt8>, count sourceCount: Int,
        _ result: UnsafeMutablePointer<UInt8>, count resultCount: Int
    ) {
        func statistics(_ pixels: UnsafeMutablePointer<UInt8>, _ count: Int, _ channel: Int) -> (Double, Double) {
            var sum = 0.0, squares = 0.0
            for i in 0..<count {
                let value = Double(pixels[i * 4 + channel])
                sum += value
                squares += value * value
            }
            let mean = sum / Double(count)
            return (mean, max(squares / Double(count) - mean * mean, 0).squareRoot())
        }
        for channel in 0..<3 {
            let (wantedMean, wantedSpread) = statistics(source, sourceCount, channel)
            let (mean, spread) = statistics(result, resultCount, channel)
            let gain = spread > 1 ? wantedSpread / spread : 1
            let table = (0..<256).map { UInt8(min(max((Double($0) - mean) * gain + wantedMean, 0), 255).rounded()) }
            for i in 0..<resultCount {
                result[i * 4 + channel] = table[Int(result[i * 4 + channel])]
            }
        }
    }
}
