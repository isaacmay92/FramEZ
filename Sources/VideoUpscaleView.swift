import SwiftUI

struct VideoUpscaleView: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let currentTime: Double

    @State private var frameTimes: [Double] = []
    @State private var sourceSize: CGSize = .zero
    @State private var tileSeconds: [Upscaler.Quality: Double] = [:]
    @State private var measuring = true

    @State private var whole = false
    @State private var start = 0.0
    @State private var end = 0.0
    @State private var quality = Upscaler.Quality.fast
    @State private var scale = 2

    @State private var job: VideoUpscaleJob?
    @State private var engine: MPVClient?
    @State private var task: Task<Void, Never>?
    @State private var output: URL?
    @State private var errorText: String?
    @State private var confirmCancel = false
    @State private var playing: VideoSource?
    @State private var showExporter = false
    @State private var message: String?

    private var duration: Double { frameTimes.last ?? 0 }

    private var range: Range<Int> {
        guard !frameTimes.isEmpty else { return 0..<0 }
        if whole { return 0..<frameTimes.count }
        let first = FrameIndex.nearest(to: start, in: frameTimes)
        let last = FrameIndex.nearest(to: end, in: frameTimes)
        return first..<max(last + 1, first + 1)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let output {
                    finishedScreen(output)
                } else if let job {
                    progressScreen(job)
                } else {
                    options
                }
            }
            .navigationTitle("AI Upscale Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") {
                        if task != nil && output == nil && errorText == nil {
                            confirmCancel = true
                        } else {
                            dismiss()
                        }
                    }
                }
            }
        }
        .task { await prepare() }
        .onDisappear {
            task?.cancel()
            engine?.shutdown()
            engine = nil
        }
        .confirmationDialog("Stop upscaling?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Stop and Discard", role: .destructive) { dismiss() }
            Button("Keep Going", role: .cancel) {}
        }
    }

    // MARK: Options

    private var options: some View {
        Form {
            Section("What to Upscale") {
                Picker("Portion", selection: $whole) {
                    Text("Time Range").tag(false)
                    Text("Whole Video").tag(true)
                }
                .pickerStyle(.segmented)

                if !whole && duration > 0 {
                    timeControl("Start", value: $start, limits: 0...duration)
                    timeControl("End", value: $end, limits: 0...duration)
                }
                LabeledContent("Length", value: whole ? clock(duration) : clock(max(end - start, 0)))
                LabeledContent("Frames", value: "\(range.count)")
            }

            Section("Quality") {
                Picker("Model", selection: $quality) {
                    ForEach(Upscaler.Quality.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Size", selection: $scale) {
                    Text("2×").tag(2)
                    Text("4×").tag(4)
                }
                .pickerStyle(.segmented)
                if sourceSize != .zero {
                    let size = VideoUpscaleJob.outputSize(sourceSize, scale: scale)
                    LabeledContent("Output", value: "\(size.width) × \(size.height)")
                }
            }

            Section {
                if measuring {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Timing your phone…")
                    }
                } else {
                    // Both choices side by side, so it is easy to compare before starting.
                    LabeledContent("Time range", value: estimate(frames: rangeFrames))
                    LabeledContent("Whole video", value: estimate(frames: frameTimes.count))
                }
            } header: {
                Text("Estimated Time (\(quality.rawValue))")
            } footer: {
                Text("Estimates are rough and get more accurate once it starts. Plug in your phone and keep FramEZ open.")
            }

            if let errorText {
                Text(errorText).foregroundStyle(.red)
            }

            Button {
                begin()
            } label: {
                Text(whole ? "Upscale Whole Video" : "Upscale Time Range").frame(maxWidth: .infinity)
            }
            .disabled(measuring || range.isEmpty || sourceSize == .zero
                      || Int(max(sourceSize.width, sourceSize.height)) >= VideoUpscaleJob.longestSide)

            if Int(max(sourceSize.width, sourceSize.height)) >= VideoUpscaleJob.longestSide {
                Text("This video is already 4K, so it can't be made larger.").font(.footnote)
            }
            if !["mp4", "mov", "m4v"].contains(url.pathExtension.lowercased()) {
                Text("Sound can only be kept for MP4 and MOV videos. This copy will be silent.").font(.footnote)
            }
        }
    }

    private var rangeFrames: Int {
        guard !frameTimes.isEmpty else { return 0 }
        let first = FrameIndex.nearest(to: start, in: frameTimes)
        return max(FrameIndex.nearest(to: end, in: frameTimes) - first + 1, 1)
    }

    private func timeControl(_ title: String, value: Binding<Double>, limits: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(clock(value.wrappedValue)).monospacedDigit()
            }
            HStack {
                Button("Back 0.1 seconds", systemImage: "minus") {
                    value.wrappedValue = max(value.wrappedValue - 0.1, limits.lowerBound)
                }
                Slider(value: value, in: limits)
                Button("Forward 0.1 seconds", systemImage: "plus") {
                    value.wrappedValue = min(value.wrappedValue + 0.1, limits.upperBound)
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
        .onChange(of: value.wrappedValue) {
            // Keep the end after the start.
            if title == "Start" { end = max(end, start) } else { start = min(start, end) }
        }
    }

    private func estimate(frames: Int) -> String {
        guard let perTile = tileSeconds[quality], sourceSize != .zero else { return "—" }
        let tiles = Upscaler.tileCount(width: Int(sourceSize.width), height: Int(sourceSize.height))
        // About 0.3 s per frame to fetch and encode, on top of the model itself.
        return "About " + span(Double(frames) * (Double(tiles) * perTile + 0.3))
    }

    // MARK: Progress, in the style of a macOS copy window

    private func progressScreen(_ job: VideoUpscaleJob) -> some View {
        VStack(spacing: 20) {
            Spacer()
            if let preview = job.preview {
                Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    // The engine needs to be on screen to produce frames.
                    if let engine {
                        EngineView(view: engine.view)
                            .frame(width: 56, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Upscaling “\(url.lastPathComponent)”").font(.subheadline.bold()).lineLimit(1)
                        HStack(spacing: 8) {
                            MacProgressBar(value: Double(job.framesDone) / Double(max(job.frameTotal, 1)))
                            Button("Stop", systemImage: "xmark.circle.fill") { confirmCancel = true }
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.secondary)
                        }
                        Text(progressText(job))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(16)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))

            if let errorText {
                Text(errorText).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            Text("Keep FramEZ open. If you leave, it pauses until you come back.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .padding()
    }

    private func progressText(_ job: VideoUpscaleJob) -> String {
        guard job.status == "Upscaling…" else { return job.status }
        let count = "Frame \(job.framesDone) of \(job.frameTotal)"
        guard let left = job.secondsLeft else { return count + " — Estimating time remaining…" }
        return count + " — About \(span(left)) remaining"
    }

    // MARK: Finished

    private func finishedScreen(_ file: URL) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
            Text("Upscale Complete").font(.title2.bold())
            if let message {
                Text(message).font(.footnote).multilineTextAlignment(.center)
            }
            Spacer()
            Group {
                Button { playing = VideoSource(url: file) } label: {
                    Text("Preview (pinch to zoom)").frame(maxWidth: .infinity)
                }
                if !url.path.contains("/Imported/") {
                    Button { saveBesideOriginal(file) } label: {
                        Text("Save in Same Folder").frame(maxWidth: .infinity)
                    }
                }
                Button { saveToPhotos(file) } label: { Text("Save to Photos").frame(maxWidth: .infinity) }
                Button { showExporter = true } label: { Text("Save to Files").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .padding()
        .fullScreenCover(item: $playing) { source in
            PlayerScreen(source: source, playlist: []) { playing = $0 }
                .presentationBackground(.clear)
        }
        .sheet(isPresented: $showExporter) {
            FileExporter(files: [file]) { saved in
                showExporter = false
                if saved { message = "Saved to Files" }
            }
            .ignoresSafeArea()
        }
    }

    private func saveBesideOriginal(_ file: URL) {
        let folder = url.deletingLastPathComponent()
        let name = file.deletingPathExtension().lastPathComponent
        var destination = folder.appending(path: "\(name).mp4")
        var number = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = folder.appending(path: "\(name) \(number).mp4")
            number += 1
        }
        do {
            try FileManager.default.copyItem(at: file, to: destination)
            message = "Saved as \(destination.lastPathComponent)"
        } catch {
            message = "Couldn't save there. Use Save to Files instead."
        }
    }

    private func saveToPhotos(_ file: URL) {
        Task {
            do {
                try await FrameTools.saveVideoToPhotos(file)
                message = "Saved to Photos"
            } catch {
                message = error.localizedDescription
            }
        }
    }

    // MARK: Work

    private func prepare() async {
        let url = self.url
        sourceSize = await Task.detached { FrameIndex.size(of: url) }.value
        frameTimes = await Task.detached { FrameIndex.times(of: url) }.value
        guard !frameTimes.isEmpty else {
            errorText = "The frames in this video couldn't be read."
            measuring = false
            return
        }
        start = min(currentTime, duration)
        end = min(start + 5, duration)
        for quality in Upscaler.Quality.allCases {
            do {
                tileSeconds[quality] = try await Task.detached {
                    try Upscaler.secondsPerTile(Upscaler.loadModel(quality))
                }.value
            } catch {
                errorText = error.localizedDescription
            }
        }
        measuring = false
    }

    private func begin() {
        guard !range.isEmpty else { return }
        errorText = nil
        let engine = MPVClient()
        let job = VideoUpscaleJob()
        let settings = VideoUpscaleJob.Settings(
            source: url, frameTimes: frameTimes, range: range,
            quality: quality, scale: scale, sourceSize: sourceSize)
        self.engine = engine
        self.job = job
        task = Task {
            // Let the progress screen put the engine's view on screen first.
            try? await Task.sleep(for: .seconds(0.5))
            do {
                output = try await job.run(settings, engine: engine)
                engine.shutdown()
                self.engine = nil
            } catch is CancellationError {
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func clock(_ seconds: Double) -> String {
        let tenths = Int((seconds * 10).rounded())
        let (h, m, s) = (tenths / 36000, tenths / 600 % 60, Double(tenths % 600) / 10)
        return h > 0 ? String(format: "%d:%02d:%04.1f", h, m, s) : String(format: "%d:%04.1f", m, s)
    }

    private func span(_ seconds: Double) -> String {
        if seconds < 60 { return "\(max(Int(seconds), 1)) seconds" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        let hours = minutes / 60
        if hours < 48 { return "\(hours) h \(minutes % 60) min" }
        return "\(hours / 24) days"
    }
}

/// The rounded blue bar from macOS file copies.
private struct MacProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.gray.opacity(0.35))
                Capsule()
                    .fill(LinearGradient(colors: [Color(red: 0.35, green: 0.67, blue: 1), Color(red: 0, green: 0.45, blue: 0.95)],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: max(proxy.size.width * min(max(value, 0), 1), value > 0 ? 8 : 0))
            }
        }
        .frame(height: 8)
        .animation(.linear(duration: 0.3), value: value)
        .accessibilityValue("\(Int(value * 100)) percent")
    }
}

private struct EngineView: UIViewRepresentable {
    let view: MetalView
    func makeUIView(context: Context) -> MetalView { view }
    func updateUIView(_ view: MetalView, context: Context) {}
}
