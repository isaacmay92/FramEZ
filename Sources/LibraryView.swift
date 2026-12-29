import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(Library.self) private var library
    @State private var current: VideoSource?
    @State private var showFiles = false
    @State private var photoItem: PhotosPickerItem?
    @State private var importing = false
    @State private var errorText: String?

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
                        "No Videos Yet",
                        systemImage: "film",
                        description: Text("Open a video from Files or Photos.")
                    )
                }
            }
            .navigationTitle("Videos")
            .toolbar {
                ToolbarItemGroup(placement: .bottomBar) {
                    Button("Files", systemImage: "folder") { showFiles = true }
                        .labelStyle(.titleAndIcon)
                    Spacer()
                    PhotosPicker(selection: $photoItem, matching: .videos, preferredItemEncoding: .current) {
                        Label("Photos", systemImage: "photo.on.rectangle")
                            .labelStyle(.titleAndIcon)
                    }
                }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result {
                current = library.open(url)
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            importing = true
            Task {
                defer { importing = false; photoItem = nil }
                do {
                    if let movie = try await item.loadTransferable(type: PickedMovie.self) {
                        current = library.open(movie.url)
                    }
                } catch {
                    errorText = error.localizedDescription
                }
            }
        }
        .onOpenURL { url in
            current = library.open(url)
        }
        .fullScreenCover(item: $current) { source in
            PlayerScreen(source: source) { current = $0 }
                .id(source.id)
                .presentationBackground(.clear)
        }
        .alert("Couldn't Open Video", isPresented: Binding(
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
            current = library.open(url)
        } else {
            errorText = "The file was moved or deleted."
            library.remove(recent)
        }
    }
}

struct RecentRow: View {
    @Environment(Library.self) private var library
    let recent: RecentVideo
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Color.gray.opacity(0.2)
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    VStack(spacing: 2) {
                        Image(systemName: "film")
                        Text((recent.name as NSString).pathExtension.uppercased()).font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(width: 64, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            Text(recent.name).lineLimit(2)
        }
        .task(id: recent.id) {
            guard let url = library.resolve(recent) else { return }
            let source = VideoSource(url: url)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 200, height: 200)
            if let result = try? await generator.image(at: .zero) {
                thumbnail = UIImage(cgImage: result.image)
            }
            withExtendedLifetime(source) {}
        }
    }
}
