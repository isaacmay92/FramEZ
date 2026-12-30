import Foundation
import Observation

/// The pictures being browsed. Keeps access to the folder or files for as long as it is open.
@Observable
final class PhotoSet: Identifiable {
    let id = UUID()
    let title: String
    var urls: [URL]
    /// Goes up when a file is overwritten, so it gets loaded again.
    var revision = 0
    @ObservationIgnored private let access: [VideoSource]

    init(title: String, urls: [URL], access: [VideoSource]) {
        self.title = title
        self.urls = urls
        self.access = access
    }
}

/// Favorites are remembered by the app; the files themselves aren't changed.
enum Favorites {
    private static let key = "favoritePhotos"

    static func id(_ url: URL) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return "\(url.lastPathComponent)|\(size)"
    }

    static var all: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: key) }
    }
}
