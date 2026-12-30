import AVFoundation
import CoreML
import Observation
import UIKit

/// Upscales a stretch of video, one frame at a time.
///
/// The player engine supplies each frame, so every playable format works. Finished frames are
/// written in short segments: if iOS interrupts the encoder, only one segment is redone.
@MainActor
@Observable
final class VideoUpscaleJob {
    static private(set) var isRunning = false

    private(set) var framesDone = 0
    private(set) var frameTotal = 0
    private(set) var secondsLeft: Double?
    private(set) var preview: UIImage?
    private(set) var status = "Preparing…"

    private static let segmentLength = 60
    static let longestSide = 3840  // largest size the video encoder reliably takes

    struct Settings {
        let source: URL
        let frameTimes: [Double]
        let range: Range<Int>
        let quality: Upscaler.Quality
        let scale: Int
        let sourceSize: CGSize
    }

    static func outputSize(_ source: CGSize, scale: Int) -> (width: Int, height: Int) {
        let factor = min(Double(scale), Double(longestSide) / Double(max(source.width, source.height, 1)))
        return (Int(Double(source.width) * factor) / 2 * 2, Int(Double(source.height) * factor) / 2 * 2)
    }

    /// Returns the finished MP4 in a temporary folder.
    func run(_ settings: Settings, engine: MPVClient) async throws -> URL {
        Self.isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            Self.isRunning = false
            UIApplication.shared.isIdleTimerDisabled = false
        }

        let folder = URL.temporaryDirectory.appending(path: "Upscale-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var finished = false
        var segments: [(file: URL, start: Double, end: Double)] = []
        defer {
            // Segments are only needed until they are joined.
            segments.forEach { try? FileManager.default.removeItem(at: $0.file) }
            if !finished { try? FileManager.default.removeItem(at: folder) }
        }

        let times = settings.frameTimes
        let range = settings.range
        frameTotal = range.count
        framesDone = 0

        status = "Loading model…"
        let quality = settings.quality
        let model = try await Task.detached { try Upscaler.loadModel(quality) }.value

        engine.set("aid", "no")
        engine.set("sid", "no")
        engine.set("pause", "yes")
        guard await engine.runAndWait(["loadfile", settings.source.path, "replace"]) else {
            throw UpscaleError.unreadable
        }

        let size = Self.outputSize(settings.sourceSize, scale: settings.scale)
        let origin = times[range.lowerBound]
        let lastGap = times.count > 1 ? times[times.count - 1] - times[times.count - 2] : 1.0 / 30
        func endTime(of index: Int) -> Double { index + 1 < times.count ? times[index + 1] : times[index] + lastGap }

        status = "Upscaling…"
        var secondsPerFrame: Double?
        var start = range.lowerBound
        var failures = 0
        while start < range.upperBound {
            try await waitUntilActive()
            let end = min(start + Self.segmentLength, range.upperBound)
            let file = folder.appending(path: "segment-\(segments.count).mp4")
            try? FileManager.default.removeItem(at: file)
            do {
                let writer = try SegmentWriter(file: file, width: size.width, height: size.height,
                                               start: times[start] - origin)
                for index in start..<end {
                    try Task.checkCancellation()
                    let began = Date()
                    // mpv shows the first frame no earlier than 5 ms before the target.
                    let target = String(format: "%.6f", times[index] + 0.0045)
                    guard await engine.runAndWait(["seek", target, "absolute+exact"]),
                          let frame = await engine.captureFrame() else { throw UpscaleError.failed }

                    let scale = settings.scale
                    let job = Task.detached(priority: .userInitiated) {
                        try Upscaler.upscale(frame, scale: scale, model: model) { _ in }
                    }
                    let large = try await withTaskCancellationHandler {
                        try await job.value
                    } onCancel: {
                        job.cancel()
                    }
                    try await writer.append(large, at: times[index] - origin)

                    framesDone = index - range.lowerBound + 1
                    let took = Date().timeIntervalSince(began)
                    let average = secondsPerFrame.map { $0 * 0.9 + took * 0.1 } ?? took
                    secondsPerFrame = average
                    secondsLeft = average * Double(frameTotal - framesDone)
                    if index % 5 == 0 || index == start {
                        preview = await UIImage(cgImage: large).byPreparingThumbnail(
                            ofSize: CGSize(width: 480, height: 480 * Double(size.height) / Double(size.width)))
                    }
                }
                let stop = endTime(of: end - 1) - origin
                try await writer.finish(at: stop)
                segments.append((file, times[start] - origin, stop))
                start = end
                failures = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Leaving the app stops the GPU and encoder. Redo this segment on return.
                failures += 1
                if failures > 3 { throw error }
                status = "Resuming…"
                try await Task.sleep(for: .seconds(2))
                try await waitUntilActive()
                _ = await engine.runAndWait(["seek", "0", "absolute+exact"])
                status = "Upscaling…"
            }
        }

        status = "Joining video and sound…"
        secondsLeft = nil
        let output = folder.appending(path: "\(settings.source.deletingPathExtension().lastPathComponent)_upscaled.mp4")
        let total = endTime(of: range.upperBound - 1) - origin
        do {
            try await join(segments, sound: settings.source, soundStart: origin, length: total, to: output)
        } catch {
            // Some sound formats can't go into an MP4 as they are; keep the picture at least.
            try? FileManager.default.removeItem(at: output)
            try await join(segments, sound: nil, soundStart: 0, length: total, to: output)
        }
        finished = true
        return output
    }

    private func waitUntilActive() async throws {
        while UIApplication.shared.applicationState != .active {
            try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
    }

    private func join(
        _ segments: [(file: URL, start: Double, end: Double)], sound: URL?, soundStart: Double,
        length: Double, to output: URL
    ) async throws {
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 90_000) }

        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw UpscaleError.failed }
        for segment in segments {
            let asset = AVURLAsset(url: segment.file)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw UpscaleError.failed }
            let range = try await track.load(.timeRange)
            try video.insertTimeRange(range, of: track, at: time(segment.start))
        }

        // iOS can read sound from MP4 and MOV, but not from MKV or WebM.
        if let sound, let track = try? await AVURLAsset(url: sound).loadTracks(withMediaType: .audio).first,
           let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let available = try await track.load(.timeRange)
            let wanted = CMTimeRange(start: time(soundStart), duration: time(length))
            let range = available.intersection(wanted)
            if range.duration > .zero {
                try audio.insertTimeRange(range, of: track, at: range.start - time(soundStart))
            }
        }

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw UpscaleError.failed }
        try await export.export(to: output, as: .mp4)
    }
}

/// Encodes a short run of frames to HEVC.
@MainActor
private final class SegmentWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let width: Int
    private let height: Int

    init(file: URL, width: Int, height: Int, start: Double) throws {
        self.width = width
        self.height = height
        writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? UpscaleError.failed }
        writer.startSession(atSourceTime: CMTime(seconds: start, preferredTimescale: 90_000))
    }

    func append(_ image: CGImage, at seconds: Double) async throws {
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing else { throw writer.error ?? UpscaleError.failed }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? UpscaleError.failed }
        var created: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        guard let buffer = created else { throw UpscaleError.memory }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.interpolationQuality = .high
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard adaptor.append(buffer, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 90_000))
        else { throw writer.error ?? UpscaleError.failed }
    }

    func finish(at seconds: Double) async throws {
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: seconds, preferredTimescale: 90_000))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? UpscaleError.failed }
    }
}
