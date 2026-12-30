import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct BrowserItem: Identifiable, Hashable {
    let url: URL
    let kind: FileKind
    let modified: Date
    var id: URL { url }
}

/// The app's own file browser. It always starts at the folder you chose.
struct BrowserView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var root = BrowseFolder.load()
    @State private var path: [URL] = []
    @State private var choosing = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let root {
                    page(root.url, access: root)
                        .id(root.id)
                } else {
                    ContentUnavailableView {
                        Label("Choose a Folder", systemImage: "folder")
                    } description: {
                        Text("Pick the top folder that holds your videos and photos. Browsing always starts there.")
                    } actions: {
                        Button("Choose Folder") { choosing = true }.buttonStyle(.glassProminent)
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { dismiss() }
                        }
                    }
                }
            }
            .navigationDestination(for: URL.self) { url in
                if let root { page(url, access: root) }
            }
        }
        .sheet(isPresented: $choosing) {
            FolderPicker { url in
                choosing = false
                guard let url else { return }
                BrowseFolder.save(url)
                path = []
                root = BrowseFolder.load()
            }
            .ignoresSafeArea()
        }
    }

    private func page(_ url: URL, access: VideoSource) -> some View {
        FolderPage(folder: url, access: access, isRoot: url == access.url,
                   open: { path.append($0) },
                   close: { dismiss() },
                   changeFolder: { choosing = true })
    }
}

private struct FolderPage: View {
    let folder: URL
    let access: VideoSource
    let isRoot: Bool
    let open: (URL) -> Void
    let close: () -> Void
    let changeFolder: () -> Void

    private struct Show: Identifiable {
        let id = UUID()
        let urls: [URL]
    }

    @State private var items: [BrowserItem] = []
    @State private var loaded = false
    @State private var selecting = false
    @State private var selected: Set<URL> = []
    @State private var favoritesOnly = false
    @State private var favorites = Favorites.all
    @State private var video: VideoSource?
    @State private var playlist: [URL] = []
    @State private var photoSet: PhotoSet?
    @State private var startIndex = 0
    @State private var slideshow: Show?
    @AppStorage("sortNewest") private var newestFirst = false

    private var visible: [BrowserItem] {
        let filtered = favoritesOnly
            ? items.filter { $0.kind == .image && favorites.contains(Favorites.id($0.url)) }
            : items
        return filtered.sorted { a, b in
            if (a.kind == .folder) != (b.kind == .folder) { return a.kind == .folder }
            if newestFirst && a.modified != b.modified { return a.modified > b.modified }
            return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
    }

    private func urls(_ kind: FileKind, onlySelected: Bool = false) -> [URL] {
        visible.filter { $0.kind == kind && (!onlySelected || selected.contains($0.url)) }.map(\.url)
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10, alignment: .top)], spacing: 14) {
                ForEach(visible) { item in
                    Button { tap(item) } label: { tile(item) }
                        .buttonStyle(.plain)
                        .disabled(selecting && item.kind == .folder)
                }
            }
            .padding(10)
        }
        .overlay {
            if loaded && visible.isEmpty {
                ContentUnavailableView(favoritesOnly ? "No Favorites" : "Nothing to Show", systemImage: "folder")
            }
        }
        .navigationTitle(selecting ? "\(selected.count) Selected" : folder.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .task { await reload() }
        .refreshable { await reload() }
        .fullScreenCover(item: $video, onDismiss: refresh) { source in
            PlayerScreen(source: source, playlist: playlist) { video = $0 }
                .id(source.id)
                .presentationBackground(.clear)
        }
        .fullScreenCover(item: $photoSet, onDismiss: refresh) { set in
            PhotoViewer(photos: set, start: startIndex)
                .presentationBackground(.clear)
        }
        .fullScreenCover(item: $slideshow) { show in
            SlideshowView(urls: show.urls)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if isRoot && !selecting {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") { close() }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            if selecting {
                Button("Done") { endSelecting() }
            } else {
                Menu {
                    Button("Select Multiple", systemImage: "checkmark.circle") { selecting = true }
                    Button("Slideshow", systemImage: "play.rectangle") {
                        slideshow = Show(urls: urls(.image))
                    }
                    .disabled(urls(.image).isEmpty)
                    Toggle("Newest First", isOn: $newestFirst)
                    Toggle("Favorite Photos Only", isOn: $favoritesOnly)
                    Divider()
                    Button("Change Start Folder", systemImage: "folder.badge.gearshape") { changeFolder() }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
        if selecting {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("View") { viewSelected() }.disabled(selected.isEmpty)
                Spacer()
                Button("Slideshow") { slideshow = Show(urls: urls(.image, onlySelected: true)) }
                    .disabled(urls(.image, onlySelected: true).isEmpty)
                Spacer()
                ShareLink(items: visible.map(\.url).filter(selected.contains))
                    .disabled(selected.isEmpty)
            }
        }
    }

    private func tile(_ item: BrowserItem) -> some View {
        VStack(spacing: 4) {
            FileThumbnail(url: item.url, kind: item.kind)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .bottomTrailing) {
                    if selecting && item.kind != .folder {
                        Image(systemName: selected.contains(item.url) ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(.white, .blue)
                            .shadow(radius: 2)
                            .padding(5)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if item.kind == .image && favorites.contains(Favorites.id(item.url)) {
                        Image(systemName: "heart.fill").font(.caption).padding(5).shadow(radius: 2)
                    }
                }
            Text(item.url.lastPathComponent)
                .fileNameStyle()
                .lineLimit(2)
                .multilineTextAlignment(.center)
        }
        .contentShape(Rectangle())
    }

    private func tap(_ item: BrowserItem) {
        if selecting {
            selected.formSymmetricDifference([item.url])
            return
        }
        switch item.kind {
        case .folder:
            open(item.url)
        case .image:
            showPictures(urls(.image), startingAt: item.url)
        case .video:
            play(item.url, list: urls(.video))
        case .other:
            break
        }
    }

    private func showPictures(_ pictures: [URL], startingAt url: URL?) {
        startIndex = url.flatMap { pictures.firstIndex(of: $0) } ?? 0
        photoSet = PhotoSet(title: folder.lastPathComponent, urls: pictures, access: [access])
    }

    private func play(_ url: URL, list: [URL]) {
        playlist = list
        video = VideoSource(url: url)
    }

    /// Selected pictures open in the viewer; if only videos are selected, they play.
    private func viewSelected() {
        let pictures = urls(.image, onlySelected: true)
        let videos = urls(.video, onlySelected: true)
        if !pictures.isEmpty {
            showPictures(pictures, startingAt: nil)
        } else if let first = videos.first {
            play(first, list: videos)
        }
    }

    private func endSelecting() {
        selecting = false
        selected = []
    }

    private func refresh() {
        favorites = Favorites.all
        Task { await reload() }
    }

    private func reload() async {
        let folder = self.folder
        items = await Task.detached(priority: .userInitiated) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: .skipsHiddenFiles)) ?? []
            return files.compactMap { url -> BrowserItem? in
                let kind = FileKind.of(url)
                guard kind != .other else { return nil }
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                return BrowserItem(url: url, kind: kind, modified: date ?? .distantPast)
            }
        }.value
        loaded = true
    }
}

struct FileThumbnail: View {
    let url: URL
    let kind: FileKind
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.18)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: kind == .folder ? "folder.fill" : kind == .image ? "photo" : "film")
                        .font(.largeTitle)
                        .foregroundStyle(kind == .folder ? Color.blue : Color.secondary)
                }
            }
            .overlay(alignment: .topTrailing) {
                if kind == .video {
                    Text(url.pathExtension.uppercased())
                        .font(.caption2.bold())
                        .padding(.horizontal, 4)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 3))
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if kind != .folder && url.isUpscaledCopy {
                    UpscaledBadge().padding(4)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: url) {
                if kind == .image {
                    image = await PhotoImages.thumbnail(url)
                } else if kind == .video {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 300, height: 300)
                    if let result = try? await generator.image(at: .zero) {
                        image = UIImage(cgImage: result.image)
                    }
                }
            }
    }
}
