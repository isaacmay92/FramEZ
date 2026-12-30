import SwiftUI
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// An open file or folder. Holds security-scoped access for as long as it is alive.
final class VideoSource: Identifiable {
    let id = UUID()
    let url: URL
    private let scoped: Bool

    init(url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    var name: String { url.deletingPathExtension().lastPathComponent }
}

enum FileKind {
    case folder, image, video, other

    private static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "wmv", "ts", "mts", "m2ts",
        "mpg", "mpeg", "ogv", "3gp", "vob",
    ]

    static func of(_ url: URL) -> FileKind {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return .folder }
        let ext = url.pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .video }
        guard let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        return .other
    }
}

/// The folder the browser starts in every time.
enum BrowseFolder {
    private static let key = "browseRoot"

    static func save(_ url: URL) {
        let access = VideoSource(url: url)
        UserDefaults.standard.set(try? url.bookmarkData(), forKey: key)
        withExtendedLifetime(access) {}
    }

    static func load() -> VideoSource? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return nil }
        if stale { save(url) }
        return VideoSource(url: url)
    }
}

/// Temporary copies of items picked from the Photos library.
enum Imports {
    static var folder: URL {
        URL.temporaryDirectory.appending(path: "Imported", directoryHint: .isDirectory)
    }

    static func keep(_ file: URL) throws -> URL {
        let subfolder = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let destination = subfolder.appending(path: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: destination)
        return destination
    }

    /// Run at launch. Also removes what earlier versions stored for the recent list.
    static func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: URL.documentsDirectory.appending(path: "Imported"))
        UserDefaults.standard.removeObject(forKey: "recentVideos")
    }
}

/// Lets PhotosPicker hand over the original files.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            PickedMovie(url: try Imports.keep(received.file))
        }
    }
}

struct PickedPhoto: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { photo in
            SentTransferredFile(photo.url)
        } importing: { received in
            PickedPhoto(url: try Imports.keep(received.file))
        }
    }
}

extension URL {
    /// Copies made by AI Upscale are named "..._upscaled" (or "..._upscaled 2").
    var isUpscaledCopy: Bool {
        deletingPathExtension().lastPathComponent
            .range(of: #"_upscaled( \d+)?$"#, options: .regularExpression) != nil
    }
}

struct UpscaledBadge: View {
    var body: some View {
        Label("Upscaled", systemImage: "wand.and.stars")
            .font(.caption2.bold())
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .foregroundStyle(.white)
            .background(Color.blue, in: Capsule())
    }
}
