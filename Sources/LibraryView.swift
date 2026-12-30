import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(Library.self) private var library
    @State private var current: VideoSource?
    @State private var photoSet: PhotoSet?
    @State private var folderSet: PhotoSet?
    @State private var showFiles = false
    @State private var pickingFolder = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var errorText: String?
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(library.recents) { recent in
                    Button { open(recent) } label: {
                        RecentRow(recent: recent)
                    }
                    .foregroundStyle(.primary)
                }
                .onDelete { offsets in
                    offsets.map { library.recents[$0] }.forEach(library.remove)
                }
            }
            .listStyle(.plain)
            .overlay {
                if importing {
                    ProgressView("Importing…")
                } else if library.recents.isEmpty {
                    ContentUnavailableView(
                        "Nothing Here Yet",
                        systemImage: "film",
                        description: Text("Open videos, photos or a folder of photos.")
                    )
                }
            }
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Files", systemImage: "doc") {
                        pickingFolder = false
                        showFiles = true
                    }
                    .labelStyle(.titleAndIcon)
                    Spacer()
                    Button("Folder", systemImage: "folder") {
                        pickingFolder = true
                        showFiles = true
                    }
                    .labelStyle(.titleAndIcon)
                    Spacer()
                    PhotosPicker(
                        selection: $photoItems, selectionBehavior: .ordered,
                        matching: .any(of: [.videos, .images]), preferredItemEncoding: .current
                    ) {
                        Label("Photos", systemImage: "photo.on.rectangle")
                            .labelStyle(.titleAndIcon)
                    }
                }
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .fileImporter(
            isPresented: $showFiles,
            allowedContentTypes: pickingFolder ? [.folder] : [.item],
            allowsMultipleSelection: !pickingFolder
        ) { result in
            if case .success(let urls) = result { open(urls) }
        }
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            importing = true
            Task {
                defer { importing = false; photoItems = [] }
                do { try await load(items) } catch { errorText = error.localizedDescription }
            }
        }
        .onOpenURL { url in open([url]) }
        .fullScreenCover(item: $photoSet) { set in
            PhotoViewer(photos: set, start: 0)
                .presentationBackground(.clear)
        }
        .fullScreenCover(item: $folderSet) { set in
            PhotoGridView(photos: set)
        }
        .fullScreenCover(item: $current) { source in
            PlayerScreen(source: source) { current = $0 }
                .id(source.id)
                .presentationBackground(.clear)
        }
        .alert("Couldn't Open", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(errorText ?? "")
        }
    }

    private func open(_ recent: RecentVideo) {
        if let url = library.resolve(recent) {
            open([url])
        } else {
            errorText = "The file was moved or deleted."
            library.remove(recent)
        }
    }

    /// A folder opens as a grid, pictures open in the photo viewer, anything else plays.
    private func open(_ urls: [URL]) {
        guard let first = urls.first else { return }
        // Start access before looking at what the items are.
        // Picking many files at once doesn't add each one to the recent list.
        let access = urls.map { library.open($0, remember: urls.count == 1) }
        if PhotoImages.isFolder(first) {
            folderSet = PhotoSet(title: first.lastPathComponent, urls: PhotoImages.images(in: first), access: access)
        } else if urls.allSatisfy(PhotoImages.isImage) {
            photoSet = PhotoSet(title: "Photos", urls: urls, access: access)
        } else if let video = access.first(where: { !PhotoImages.isImage($0.url) }) {
            current = video
        }
    }

    private func load(_ items: [PhotosPickerItem]) async throws {
        var pictures: [URL] = []
        for item in items {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if let movie = try await item.loadTransferable(type: PickedMovie.self) {
                    // One video at a time; choosing several plays the first.
                    if items.count == 1 || items.first == item {
                        open([movie.url])
                        return
                    }
                    try? FileManager.default.removeItem(at: movie.url.deletingLastPathComponent())
                }
            } else if let photo = try await item.loadTransferable(type: PickedPhoto.self) {
                pictures.append(photo.url)
            }
        }
        guard pictures.count > 1 else {
            open(pictures)
            return
        }
        // Gather them into one folder, so they stay together in the recent list.
        let folder = try Library.newImportFolder()
            .appending(path: "\(pictures.count) Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (number, url) in pictures.enumerated() {
            let name = String(format: "%04d_%@", number + 1, url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: folder.appending(path: name))
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        open([folder])
    }
}

struct RecentRow: View {
    @Environment(Library.self) private var library
    let recent: RecentVideo
    @State private var thumbnail: UIImage?
    @State private var symbol = "film"

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Color.gray.opacity(0.2)
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    VStack(spacing: 2) {
                        Image(systemName: symbol)
                        Text((recent.name as NSString).pathExtension.uppercased()).font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(width: 64, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            Text(recent.name).fileNameStyle().lineLimit(2)
        }
        .task(id: recent.id) {
            guard let url = library.resolve(recent) else { return }
            let source = VideoSource(url: url)
            defer { withExtendedLifetime(source) {} }
            if PhotoImages.isFolder(url) {
                symbol = "folder"
                return
            }
            if PhotoImages.isImage(url) {
                symbol = "photo"
                thumbnail = await PhotoImages.thumbnail(url)
                return
            }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 200, height: 200)
            if let result = try? await generator.image(at: .zero) {
                thumbnail = UIImage(cgImage: result.image)
            }
        }
    }
}
