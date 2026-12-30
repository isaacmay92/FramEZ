import CoreTransferable
import Foundation
import Observation
import UniformTypeIdentifiers

/// An open video. Holds security-scoped access for as long as it is alive.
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

struct RecentVideo: Codable, Identifiable {
    var id = UUID()
    var name: String
    var bookmark: Data
}

@Observable
final class Library {
    private(set) var recents: [RecentVideo] = []
    private let key = "recentVideos"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode([RecentVideo].self, from: data) {
            recents = saved
        }
    }

    static var importFolder: URL {
        URL.documentsDirectory.appending(path: "Imported", directoryHint: .isDirectory)
    }

    /// Copies of items picked from the Photos library are kept in their own subfolder.
    static func newImportFolder() throws -> URL {
        let folder = importFolder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func open(_ url: URL, remember: Bool = true) -> VideoSource {
        let source = VideoSource(url: url)
        if remember, let bookmark = try? url.bookmarkData() {
            let name = url.lastPathComponent
            recents.filter { resolve($0)?.standardizedFileURL == url.standardizedFileURL }
                .forEach { old in recents.removeAll { $0.id == old.id } }
            recents.insert(RecentVideo(name: name, bookmark: bookmark), at: 0)
            while recents.count > 30 { recents.removeLast() }
            save()
        }
        return source
    }

    func resolve(_ recent: RecentVideo) -> URL? {
        var stale = false
        return try? URL(resolvingBookmarkData: recent.bookmark, bookmarkDataIsStale: &stale)
    }

    func remove(_ recent: RecentVideo) {
        // Videos copied in from Photos belong to the app, so delete the copy too.
        if let url = resolve(recent), url.path.contains("/Documents/Imported/") {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        recents.removeAll { $0.id == recent.id }
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(recents), forKey: key)
    }
}

/// Lets PhotosPicker hand over the original files.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            PickedMovie(url: try keep(received.file))
        }
    }
}

struct PickedPhoto: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { photo in
            SentTransferredFile(photo.url)
        } importing: { received in
            PickedPhoto(url: try keep(received.file))
        }
    }
}

/// The file from the picker is temporary, so copy it before it disappears.
private func keep(_ file: URL) throws -> URL {
    let destination = try Library.newImportFolder().appending(path: file.lastPathComponent)
    try FileManager.default.copyItem(at: file, to: destination)
    return destination
}
