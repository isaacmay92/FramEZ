import ImageIO
import Photos
import UniformTypeIdentifiers

enum ImageFormat: String, CaseIterable, Identifiable {
    case png = "PNG", jpeg = "JPEG", heic = "HEIC"

    var id: String { rawValue }

    var type: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .heic: return .heic
        }
    }
}

enum FrameError: LocalizedError {
    case captureFailed
    case writeFailed
    case photosDenied

    var errorDescription: String? {
        switch self {
        case .captureFailed: return "That frame couldn't be captured."
        case .writeFailed: return "The image couldn't be written."
        case .photosDenied: return "Allow FramEZ to add photos in Settings, then try again."
        }
    }
}

enum FrameTools {
    static func fileName(_ video: String, time: Double) -> String {
        let ms = Int((time * 1000).rounded())
        return String(format: "%@_%02d-%02d-%02d.%03d", video,
                      ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    static func write(_ image: CGImage, name: String, format: ImageFormat) throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "\(name).\(format.type.preferredFilenameExtension ?? "png")")
        guard let destination = CGImageDestinationCreateWithURL(
            file as CFURL, format.type.identifier as CFString, 1, nil
        ) else { throw FrameError.writeFailed }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { throw FrameError.writeFailed }
        return file
    }

    /// Converts an already saved PNG to the chosen format.
    static func convert(_ file: URL, to format: ImageFormat) throws -> URL {
        if format == .png { return file }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw FrameError.writeFailed }
        return try write(image, name: file.deletingPathExtension().lastPathComponent, format: format)
    }

    static func saveVideoToPhotos(_ file: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw FrameError.photosDenied }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: file, options: nil)
        }
    }

    static func saveToPhotos(_ files: [URL]) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw FrameError.photosDenied }
        try await PHPhotoLibrary.shared().performChanges {
            for file in files {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: nil)
            }
        }
    }
}
