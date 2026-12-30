import SwiftUI

struct PlayerScreen: View {
    @Environment(\.dismiss) private var dismiss
    let playlist: [URL]
    let switchTo: (VideoSource) -> Void

    @State private var model: PlayerModel
    @State private var showControls = true
    @State private var showList = false
    @State private var showSettings = false
    @State private var upscaleFrame: Frame?
    @State private var showVideoUpscale = false
    @State private var dragOffset: CGFloat = 0
    @State private var exportedFiles: [URL] = []
    @State private var showExporter = false
    @State private var busy = false
    @State private var message: String?
    @AppStorage("imageFormat") private var format = ImageFormat.png
    @AppStorage("swipeToStep") private var swipeToStep = true

    private struct Frame: Identifiable {
        let id = UUID()
        let url: URL
    }

    init(source: VideoSource, playlist: [URL], switchTo: @escaping (VideoSource) -> Void) {
        self.playlist = playlist
        self.switchTo = switchTo
        _model = State(initialValue: PlayerModel(source: source))
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(1 - min(dragOffset / 400, 0.8))
                .ignoresSafeArea()

            ZoomPlayerView(
                content: model.engine.view,
                videoSize: model.videoSize,
                onResize: { model.viewResized() },
                swipeEnabled: swipeToStep,
                onSwipe: { phase in
                    switch phase {
                    case .began: model.beginSwipe()
                    case .moved(let frames): model.swipe(by: frames)
                    case .ended: model.endSwipe()
                    }
                },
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

            if let error = model.errorText {
                ContentUnavailableView("Can't Play Video", systemImage: "exclamationmark.triangle", description: Text(error))
                    .allowsHitTesting(false)
            }

            if model.swipingFrames {
                Text(model.frameLabel)
                    .font(.headline.monospacedDigit())
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .glassEffect()
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 70)
                    .allowsHitTesting(false)
            }

            if busy {
                ProgressView("Saving…")
                    .padding(20)
                    .glassEffect(in: .rect(cornerRadius: 20))
            }

            if let message {
                Text(message)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .glassEffect()
                    .padding(.horizontal, 24)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 80)
                    .allowsHitTesting(false)
            }
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(showControls ? .automatic : .hidden)
        .task {
            model.load()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            model.tearDown()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .sheet(isPresented: $showList) { videoList }
        .fullScreenCover(isPresented: $showVideoUpscale) {
            VideoUpscaleView(url: model.source.url, currentTime: model.currentTime)
        }
        .sheet(item: $upscaleFrame) { frame in
            let video = model.source.url
            UpscaleView(url: frame.url,
                        folder: video.path.contains("/Imported/") ? nil : video.deletingLastPathComponent(),
                        canReplace: false) { _ in flash("Upscaled frame saved") }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(isPresented: $showExporter) {
            FileExporter(files: exportedFiles) { saved in
                showExporter = false
                if saved { flash("Saved to Files") }
            }
            .ignoresSafeArea()
        }
    }

    // MARK: Controls

    private var controls: some View {
        ZStack {
            Color.black.opacity(model.frameMode ? 0 : 0.35)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 14) {
                topBar
                Spacer()
                if model.frameMode {
                    frameControls
                } else {
                    playbackControls
                }
                bottomBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            if !model.frameMode {
                transport
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            circleButton("xmark", label: "Close") { dismiss() }
            Menu {
                Text("\(Int(model.videoSize.width)) × \(Int(model.videoSize.height))")
                Text("\(model.frameRate, specifier: "%.2f") frames per second")
                Text(model.codec)
                Text(timeText(model.duration))
            } label: {
                HStack(spacing: 6) {
                    Text(model.source.name).fileNameStyle().lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption.bold())
                }
                .foregroundStyle(.white)
            }
            Spacer()
            if playlist.count > 1 {
                circleButton("list.bullet", label: "Videos in this list") { showList = true }
            }
        }
    }

    private var transport: some View {
        HStack(spacing: 36) {
            circleButton("10.arrow.trianglehead.counterclockwise", label: "Back 10 seconds", size: 52) {
                model.skip(-10)
            }
            circleButton(model.isPlaying ? "pause.fill" : "play.fill", label: "Play or pause", size: 76, font: .largeTitle) {
                model.togglePlay()
            }
            circleButton("10.arrow.trianglehead.clockwise", label: "Forward 10 seconds", size: 52) {
                model.skip(10)
            }
        }
    }

    private var playbackControls: some View {
        VStack(spacing: 10) {
            HStack {
                Spacer()
                speedMenu
            }
            HStack(spacing: 10) {
                Text(timeText(model.currentTime))
                Slider(
                    value: Binding(get: { model.currentTime }, set: { model.scrub(to: $0) }),
                    in: 0...max(model.duration, 0.1),
                    onEditingChanged: { editing in if !editing { model.endScrub() } }
                )
                .sliderThumbVisibility(.hidden)
                .tint(.white)
                Text("−" + timeText(model.duration - model.currentTime))
            }
            .font(.footnote.monospacedDigit())
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .glassEffect()
        }
    }

    private var speedMenu: some View {
        Menu {
            Picker("Speed", selection: Binding(get: { model.speed }, set: { model.speed = $0 })) {
                ForEach(PlayerModel.speeds, id: \.self) { speed in
                    Text("\(speed.formatted())×").tag(speed)
                }
            }
        } label: {
            Group {
                if model.speed == 1 {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                } else {
                    Text("\(model.speed.formatted())×").font(.footnote.bold())
                }
            }
            .foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: .circle)
        }
        .accessibilityLabel("Playback speed")
    }

    private var frameControls: some View {
        let isMarked = model.marked[model.timeKey] != nil
        return VStack(spacing: 10) {
            Text("\(model.frameLabel)  ·  \(String(format: "%.3f", model.currentTime)) s")
                .font(.footnote.monospacedDigit().weight(.semibold))

            Slider(
                value: Binding(get: { model.currentTime }, set: { model.seek(to: $0) }),
                in: 0...max(model.duration, 0.1)
            )
            .tint(.white)

            HStack(spacing: 14) {
                circleButton("backward.frame.fill", label: "Previous frame", size: 56) { model.step(forward: false) }
                    .buttonRepeatBehavior(.enabled)
                circleButton(isMarked ? "bookmark.fill" : "bookmark", label: "Mark frame", size: 56) { mark() }
                saveMenu
                circleButton("wand.and.stars", label: "AI upscale this frame", size: 56) { upscaleCurrentFrame() }
                circleButton("forward.frame.fill", label: "Next frame", size: 56) { model.step(forward: true) }
                    .buttonRepeatBehavior(.enabled)
            }
        }
        .padding(14)
        .glassEffect(in: .rect(cornerRadius: 28))
    }

    private var saveMenu: some View {
        Menu {
            Section("This frame") {
                Button("Save to Photos", systemImage: "photo") { save(marks: false, toPhotos: true) }
                Button("Save to Files", systemImage: "folder") { save(marks: false, toPhotos: false) }
            }
            if !model.marked.isEmpty {
                Section("Marked frames (\(model.marked.count))") {
                    Button("Save all to Photos", systemImage: "photo.stack") { save(marks: true, toPhotos: true) }
                    Button("Save all to Files", systemImage: "folder") { save(marks: true, toPhotos: false) }
                    Button("Clear marks", systemImage: "bookmark.slash", role: .destructive) { model.clearMarks() }
                }
            }
            Picker("Format", selection: $format) {
                ForEach(ImageFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
        } label: {
            Image(systemName: "square.and.arrow.down")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
                .overlay(alignment: .topTrailing) {
                    if !model.marked.isEmpty {
                        Text("\(model.marked.count)")
                            .font(.caption2.bold())
                            .padding(5)
                            .background(.blue, in: Capsule())
                    }
                }
        }
        .disabled(busy)
        .accessibilityLabel("Save frames")
    }

    private var bottomBar: some View {
        HStack {
            Menu {
                Button("File Name Font", systemImage: "textformat") { showSettings = true }
                Button("AI Upscale Video", systemImage: "sparkles.tv") {
                    if model.isPlaying { model.togglePlay() }
                    showVideoUpscale = true
                }
                .disabled(model.videoSize == .zero)
                Button("AI Upscale This Frame", systemImage: "wand.and.stars") { upscaleCurrentFrame() }
                    .disabled(model.videoSize == .zero)
                Toggle("Swipe to Step Frames", isOn: $swipeToStep)
                Toggle("Loop", isOn: Binding(get: { model.loops }, set: { model.loops = $0 }))
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .accessibilityLabel("More")

            Spacer()

            Button {
                model.frameMode ? model.exitFrameMode() : model.enterFrameMode()
            } label: {
                Label(model.frameMode ? "Done" : "Frames", systemImage: model.frameMode ? "checkmark" : "film.stack")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .frame(height: 46)
                    .contentShape(Capsule())
                    .glassEffect(.regular.interactive())
            }
            .disabled(model.videoSize == .zero)

            Spacer()

            ShareLink(item: model.source.url) {
                Image(systemName: "square.and.arrow.up")
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .accessibilityLabel("Share video")
        }
    }

    private var videoList: some View {
        NavigationStack {
            List(playlist, id: \.self) { url in
                Button {
                    showList = false
                    if url != model.source.url { switchTo(VideoSource(url: url)) }
                } label: {
                    HStack(spacing: 12) {
                        FileThumbnail(url: url, kind: .video)
                            .frame(width: 64, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        Text(url.lastPathComponent).fileNameStyle().lineLimit(2)
                        Spacer()
                        if url == model.source.url { Image(systemName: "checkmark") }
                    }
                }
                .foregroundStyle(.primary)
            }
            .navigationTitle("Videos")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private func circleButton(
        _ symbol: String, label: String, size: CGFloat = 46, font: Font = .title3, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(font)
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .accessibilityLabel(label)
    }

    // MARK: Saving

    private func upscaleCurrentFrame() {
        if model.isPlaying { model.togglePlay() }
        Task {
            do {
                let url = try await model.captureCurrent(format: .png)
                upscaleFrame = Frame(url: url)
            } catch {
                flash(error.localizedDescription)
            }
        }
    }

    private func mark() {
        Task {
            do { try await model.toggleMark() } catch { flash(error.localizedDescription) }
        }
    }

    private func save(marks: Bool, toPhotos: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let files: [URL]
                if marks {
                    files = try model.marked.sorted { $0.key < $1.key }
                        .map { try FrameTools.convert($0.value, to: format) }
                } else {
                    files = [try await model.captureCurrent(format: format)]
                }
                if toPhotos {
                    try await FrameTools.saveToPhotos(files)
                    flash(files.count == 1 ? "Saved to Photos" : "Saved \(files.count) frames to Photos")
                } else {
                    exportedFiles = files
                    showExporter = true
                }
            } catch {
                flash(error.localizedDescription)
            }
        }
    }

    private func flash(_ text: String) {
        message = text
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if message == text { message = nil }
        }
    }

    private func timeText(_ seconds: Double) -> String {
        let total = Int(max(seconds.isFinite ? seconds : 0, 0))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
