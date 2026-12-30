import PhotosUI
import SwiftUI

struct StartView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var browsing = false
    @State private var video: VideoSource?
    @State private var videoList: [URL] = []
    @State private var photoSet: PhotoSet?
    @State private var showPhotos = false
    @State private var multiple = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var showSettings = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Spacer()
                Image(systemName: "film.stack").font(.system(size: 64)).foregroundStyle(.secondary)
                Text("FramEZ").font(.largeTitle.bold())
                Spacer()

                Button { browsing = true } label: {
                    Label("Browse Files", systemImage: "folder").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)

                Menu {
                    Button("Choose One", systemImage: "photo") { pickPhotos(multiple: false) }
                    Button("Select Multiple", systemImage: "checkmark.circle") { pickPhotos(multiple: true) }
                } label: {
                    Label("Photos Library", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
            .controlSize(.large)
            .padding(24)
            .overlay {
                if importing { ProgressView("Importing…").padding(20).glassEffect(in: .rect(cornerRadius: 20)) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .photosPicker(
            isPresented: $showPhotos, selection: $photoItems,
            maxSelectionCount: multiple ? nil : 1,
            selectionBehavior: multiple ? .ordered : .default,
            matching: .any(of: [.videos, .images]), preferredItemEncoding: .current
        )
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            importing = true
            Task {
                defer { importing = false; photoItems = [] }
                do { try await load(items) } catch { errorText = error.localizedDescription }
            }
        }
        .onOpenURL { url in openFromOutside(url) }
        // Leaving the app always brings you back to this screen.
        .onChange(of: scenePhase) { _, phase in
            // A long upscale is paused instead of thrown away.
            if phase == .background && !VideoUpscaleJob.isRunning { reset() }
        }
        .fullScreenCover(isPresented: $browsing) { BrowserView() }
        .fullScreenCover(item: $photoSet) { set in
            PhotoViewer(photos: set, start: 0)
                .presentationBackground(.clear)
        }
        .fullScreenCover(item: $video) { source in
            PlayerScreen(source: source, playlist: videoList) { video = $0 }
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

    private func reset() {
        browsing = false
        showSettings = false
        showPhotos = false
        video = nil
        photoSet = nil
    }

    private func pickPhotos(multiple: Bool) {
        self.multiple = multiple
        showPhotos = true
    }

    /// "Open in FramEZ" from the Files app or another app.
    private func openFromOutside(_ url: URL) {
        let source = VideoSource(url: url)
        let wasBusy = browsing || video != nil || photoSet != nil || showSettings
        reset()
        Task {
            // Give a screen that is closing time to finish.
            if wasBusy { try? await Task.sleep(for: .seconds(0.6)) }
            if FileKind.of(url) == .image {
                photoSet = PhotoSet(title: "Photos", urls: [url], access: [source])
            } else {
                videoList = []
                video = source
            }
        }
    }

    private func load(_ items: [PhotosPickerItem]) async throws {
        var pictures: [URL] = []
        var movies: [URL] = []
        for item in items {
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                if let movie = try await item.loadTransferable(type: PickedMovie.self) { movies.append(movie.url) }
            } else if let photo = try await item.loadTransferable(type: PickedPhoto.self) {
                pictures.append(photo.url)
            }
        }
        if !pictures.isEmpty {
            photoSet = PhotoSet(title: "Photos", urls: pictures, access: [])
        } else if let first = movies.first {
            videoList = movies
            video = VideoSource(url: first)
        }
    }
}
