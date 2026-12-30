import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Loads pictures at the size they are needed, so large folders don't run out of memory.
enum PhotoImages {
    private static let thumbnails: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 600
        return cache
    }()

    static func isImage(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
    }

    static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// The pictures directly inside a folder, in the order the Files app sorts names.
    static func images(in folder: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return files.filter(isImage)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func load(_ url: URL, maxPixels: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { decode(url, maxPixels: maxPixels) }.value
    }

    /// Call after a file's contents change.
    static func forget(_ url: URL) {
        thumbnails.removeObject(forKey: url as NSURL)
    }

    static func thumbnail(_ url: URL) async -> UIImage? {
        if let cached = thumbnails.object(forKey: url as NSURL) { return cached }
        guard let image = await load(url, maxPixels: 300) else { return nil }
        thumbnails.setObject(image, forKey: url as NSURL)
        return image
    }

    private static func decode(_ url: URL, maxPixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,  // respects camera rotation
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary
        let count = CGImageSourceGetCount(source)
        let isGIF = CGImageSourceGetType(source) as String? == UTType.gif.identifier
        guard isGIF, count > 1, maxPixels > 300 else {
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options).map { UIImage(cgImage: $0) }
        }

        // Animated GIF, limited in size and length to keep memory reasonable.
        let smaller = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 900,
        ] as CFDictionary
        var frames: [UIImage] = []
        var duration = 0.0
        for i in 0..<min(count, 200) {
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, i, smaller) else { continue }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0.1
            duration += delay > 0.011 ? delay : 0.1
            frames.append(UIImage(cgImage: frame))
        }
        return UIImage.animatedImage(with: frames, duration: duration)
    }

    /// Rows for the information sheet.
    static func details(_ url: URL) -> [(String, String)] {
        var rows: [(String, String)] = [("Name", url.lastPathComponent)]
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        if let size = values?.fileSize {
            rows.append(("Size", ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return rows }
        if let w = properties[kCGImagePropertyPixelWidth] as? Int,
           let h = properties[kCGImagePropertyPixelHeight] as? Int {
            rows.append(("Dimensions", "\(w) × \(h)"))
        }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        if let taken = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            rows.append(("Taken", taken))
        } else if let modified = values?.contentModificationDate {
            rows.append(("Modified", modified.formatted(date: .abbreviated, time: .shortened)))
        }
        if let model = tiff[kCGImagePropertyTIFFModel] as? String { rows.append(("Camera", model)) }
        if let lens = exif[kCGImagePropertyExifLensModel] as? String { rows.append(("Lens", lens)) }
        if let f = exif[kCGImagePropertyExifFNumber] as? Double { rows.append(("Aperture", "ƒ/\(f.formatted())")) }
        if let t = exif[kCGImagePropertyExifExposureTime] as? Double, t > 0 {
            rows.append(("Shutter", t < 1 ? "1/\(Int((1 / t).rounded())) s" : "\(t.formatted()) s"))
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first { rows.append(("ISO", "\(iso)")) }
        if let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any],
           var latitude = gps[kCGImagePropertyGPSLatitude] as? Double,
           var longitude = gps[kCGImagePropertyGPSLongitude] as? Double {
            if gps[kCGImagePropertyGPSLatitudeRef] as? String == "S" { latitude.negate() }
            if gps[kCGImagePropertyGPSLongitudeRef] as? String == "W" { longitude.negate() }
            rows.append(("Location", String(format: "%.5f, %.5f", latitude, longitude)))
        }
        return rows
    }
}
