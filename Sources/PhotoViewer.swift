import SwiftUI

struct PhotoViewer: View {
    @Environment(\.dismiss) private var dismiss
    let photos: PhotoSet

    @State private var index: Int
    @State private var showControls = true
    @State private var dragOffset: CGFloat = 0
    @State private var favorites = Favorites.all
    @State private var showInfo = false
    @State private var confirmDelete = false
    @State private var showSlideshow = false
    @State private var showUpscale = false
    @State private var message: String?

    init(photos: PhotoSet, start: Int) {
        self.photos = photos
        _index = State(initialValue: start)
    }

    private var current: URL? {
        photos.urls.indices.contains(index) ? photos.urls[index] : nil
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(1 - min(dragOffset / 400, 0.8))
                .ignoresSafeArea()

            PhotoPager(
                urls: photos.urls,
                revision: photos.revision,
                index: $index,
                onTap: { withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() } },
                onDrag: { dragOffset = $0 },
                onDragEnd: { distance, velocity in
                    if distance > 120 || velocity > 900 {
                        dismiss()
                    } else {
                        withAnimation(.spring) { dragOffset = 0 }
                    }
                }
            )
            .ignoresSafeArea()
            .scaleEffect(1 - min(dragOffset / 2000, 0.2))
            .offset(y: dragOffset)

            if showControls && dragOffset == 0 {
                controls.transition(.opacity)
            }

            if let message {
                Text(message)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .glassEffect()
                    .allowsHitTesting(false)
            }
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(showControls ? .automatic : .hidden)
        .sheet(isPresented: $showInfo) { info }
        .sheet(isPresented: $showUpscale) {
            if let current {
                // Photos picked from the library are temporary copies with no folder to save into.
                let imported = current.path.contains("/Imported/")
                UpscaleView(url: current, folder: imported ? nil : current.deletingLastPathComponent(),
                            canReplace: !imported, allowUltra: true) { outcome in upscaled(current, outcome) }
            }
        }
        .fullScreenCover(isPresented: $showSlideshow) {
            SlideshowView(urls: photos.urls, start: index)
        }
        .confirmationDialog("Delete this photo?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete File", role: .destructive) { delete() }
        } message: {
            Text("This removes the file from its folder. It may not be recoverable.")
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack {
                button("xmark", "Close") { dismiss() }
                Spacer()
                VStack(spacing: 0) {
                    Text(current?.deletingPathExtension().lastPathComponent ?? "")
                        .fileNameStyle().lineLimit(1)
                    HStack(spacing: 6) {
                        Text("\(index + 1) of \(photos.urls.count)")
                            .font(.caption).foregroundStyle(.secondary)
                        if current?.isUpscaledCopy == true { UpscaledBadge() }
                    }
                }
                Spacer()
                button("wand.and.stars", "AI Upscale") { showUpscale = true }
                    .disabled(current?.pathExtension.lowercased() == "gif")
                button("play.rectangle", "Slideshow") { showSlideshow = true }
            }

            Spacer()

            if photos.urls.count > 1 { filmstrip }

            HStack {
                if let current {
                    ShareLink(item: current) { icon("square.and.arrow.up") }
                    Spacer()
                    button(favorites.contains(Favorites.id(current)) ? "heart.fill" : "heart", "Favorite") {
                        favorites.formSymmetricDifference([Favorites.id(current)])
                        Favorites.all = favorites
                    }
                    Spacer()
                    button("info.circle", "Info") { showInfo = true }
                    Spacer()
                    button("square.and.arrow.down", "Save to Photos") { save(current) }
                    Spacer()
                    button("trash", "Delete") { confirmDelete = true }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 3) {
                    ForEach(Array(photos.urls.enumerated()), id: \.element) { i, url in
                        Thumbnail(url: url)
                            .id(photos.revision)
                            .frame(width: i == index ? 52 : 32, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .onTapGesture { index = i }
                            .id(i)
                    }
                }
                .padding(.horizontal, 4)
            }
            .frame(height: 48)
            .onAppear { proxy.scrollTo(index, anchor: .center) }
            .onChange(of: index) { _, new in
                withAnimation { proxy.scrollTo(new, anchor: .center) }
            }
        }
    }

    private var info: some View {
        NavigationStack {
            List(current.map(PhotoImages.details) ?? [], id: \.0) { row in
                LabeledContent(row.0, value: row.1)
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.title3)
            .foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: .circle)
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol) }
            .accessibilityLabel(label)
    }

    private func save(_ url: URL) {
        Task {
            do {
                try await FrameTools.saveToPhotos([url])
                flash("Saved to Photos")
            } catch {
                flash(error.localizedDescription)
            }
        }
    }

    private func upscaled(_ url: URL, _ outcome: UpscaleView.Outcome) {
        switch outcome {
        case .replaced:
            PhotoImages.forget(url)
            // Favorites are matched by name and size, so carry this one over.
            if let old = favorites.first(where: { $0.hasPrefix(url.lastPathComponent + "|") }) {
                favorites.remove(old)
                favorites.insert(Favorites.id(url))
                Favorites.all = favorites
            }
            photos.revision += 1
            flash("Original replaced")
        case .created(let file):
            photos.urls.insert(file, at: min(index + 1, photos.urls.count))
            index = min(index + 1, photos.urls.count - 1)
            flash("Saved as \(file.lastPathComponent)")
        }
    }

    private func delete() {
        guard let url = current else { return }
        do {
            try FileManager.default.removeItem(at: url)
            photos.urls.removeAll { $0 == url }
            if photos.urls.isEmpty {
                dismiss()
            } else {
                index = min(index, photos.urls.count - 1)
            }
        } catch {
            flash(error.localizedDescription)
        }
    }

    private func flash(_ text: String) {
        message = text
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if message == text { message = nil }
        }
    }
}

struct Thumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Color.gray.opacity(0.2)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: url) { image = await PhotoImages.thumbnail(url) }
    }
}
