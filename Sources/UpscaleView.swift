import SwiftUI
import UniformTypeIdentifiers

struct UpscaleView: View {
    enum Outcome {
        case replaced
        case created(URL)
    }

    @Environment(\.dismiss) private var dismiss
    let url: URL
    /// Where "Save as New" puts the file. Nil when there is no folder, such as a Photos library pick.
    let folder: URL?
    /// False for video frames, which have no original photo to overwrite.
    let canReplace: Bool
    let onSaved: (Outcome) -> Void

    @State private var working: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var quality = Upscaler.Quality.best
    @State private var started = Date()
    @State private var result: CGImage?
    @State private var preview: UIImage?
    @State private var original: UIImage?
    @State private var showPreview = false
    @State private var saving = false
    @State private var confirmReplace = false
    @State private var exported: [URL] = []
    @State private var showExporter = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                picture
                if let message {
                    Text(message).font(.footnote).multilineTextAlignment(.center)
                }
                if result != nil {
                    Button { showPreview = true } label: {
                        Text("Open Preview").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                } else if working != nil {
                    ProgressView(value: progress) {
                        Text("Upscaling… \(Int(progress * 100))%\(timeLeft)")
                    }
                    Text(quality == .diffusion
                         ? "Keep the app open and plugged in. Diffusion can take up to about half an hour."
                         : quality == .maximum
                         ? "Keep the app open. Max is very slow, especially on large photos."
                         : "Keep the app open. Large photos can take several minutes.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    scaleButtons
                }
            }
            .padding()
            .navigationTitle("AI Upscale")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(working != nil)
        .task { original = await PhotoImages.load(url, maxPixels: 2500) }
        .onDisappear {
            working?.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .fullScreenCover(isPresented: $showPreview) { previewScreen }
    }

    private var previewScreen: some View {
        UpscalePreview(
            upscaled: preview ?? UIImage(), original: original, message: message,
            onClose: { showPreview = false }
        ) {
            saveButtons
        }
        .sheet(isPresented: $showExporter) {
            FileExporter(files: exported) { saved in
                showExporter = false
                if saved { finish() }
            }
            .ignoresSafeArea()
        }
        .confirmationDialog("Replace the original photo?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace Original", role: .destructive) { replace() }
        } message: {
            Text("The original file is overwritten and can't be recovered.")
        }
    }

    /// Closes the preview first, then this sheet.
    private func finish() {
        showPreview = false
        Task {
            try? await Task.sleep(for: .seconds(0.4))
            dismiss()
        }
    }

    private var picture: some View {
        Group {
            if let image = preview ?? original {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var scaleButtons: some View {
        let size = Upscaler.pixelSize(of: url) ?? .zero
        return VStack(spacing: 10) {
            Text("\(Int(size.width)) × \(Int(size.height)) now").font(.subheadline)
            Picker("Model", selection: $quality) {
                ForEach(Upscaler.Quality.forPictures) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(description)
                .font(.caption).foregroundStyle(.secondary)
            // Diffusion shrinks large pictures first.
            let used = quality == .diffusion ? DiffusionUpscaler.inputSize(size) : size
            if used != size {
                Text("Shrunk to \(Int(used.width)) × \(Int(used.height)) first, so it finishes in reasonable time.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach([2, 4], id: \.self) { scale in
                let width = Int(used.width) * scale, height = Int(used.height) * scale
                Button {
                    start(scale)
                } label: {
                    Text("\(scale)×  →  \(width) × \(height)").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(width == 0 || width * height > Upscaler.maxOutputPixels)
            }
            Text("Sizes that would be too large for the phone's memory are greyed out.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var saveButtons: some View {
        VStack(spacing: 8) {
            if folder != nil {
                Button { saveNew() } label: { Text("Save as New Photo").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
            }
            if canReplace && Upscaler.writableType(of: url) != nil {
                Button(role: .destructive) { confirmReplace = true } label: {
                    Text("Replace Original").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
            Button { saveToPhotos() } label: { Text("Save to Photos").frame(maxWidth: .infinity) }
                .buttonStyle(.glass)
            Button { saveToFiles() } label: { Text("Save to Files").frame(maxWidth: .infinity) }
                .buttonStyle(.glass)
        }
        .disabled(saving)
    }

    private func start(_ scale: Int) {
        message = nil
        progress = 0
        started = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        let url = self.url
        let quality = self.quality
        working = Task {
            let job = Task.detached(priority: .userInitiated) {
                let report: @Sendable (Double) -> Void = { value in
                    Task { @MainActor in progress = value }
                }
                return quality == .diffusion
                    ? try DiffusionUpscaler.upscale(url, scale: scale, progress: report)
                    : try Upscaler.upscale(url, scale: scale, quality: quality, progress: report)
            }
            do {
                let image = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                preview = await UIImage(cgImage: image).byPreparingThumbnail(
                    ofSize: fitted(image, longSide: 8192))
                result = image
                showPreview = true
            } catch is CancellationError {
            } catch {
                message = error.localizedDescription
            }
            working = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var description: String {
        switch quality {
        case .diffusion: return "Redraws and invents texture. Slowest, and faces or small text can change."
        case .maximum: return "Sharp and faithful, but several times slower."
        default: return "Good detail in reasonable time."
        }
    }

    private var timeLeft: String {
        guard progress > 0.005 else { return "" }
        let seconds = Date().timeIntervalSince(started) * (1 - progress) / progress
        return seconds < 90 ? " — about \(Int(seconds) + 1) s left" : " — about \(Int(seconds / 60)) min left"
    }

    private func fitted(_ image: CGImage, longSide: CGFloat) -> CGSize {
        let ratio = min(longSide / CGFloat(max(image.width, image.height)), 1)
        return CGSize(width: CGFloat(image.width) * ratio, height: CGFloat(image.height) * ratio)
    }

    /// Formats that can't be written (such as WebP) are saved as JPEG.
    private var outputType: UTType { Upscaler.writableType(of: url) ?? .jpeg }

    private var outputName: String {
        let ext = Upscaler.writableType(of: url) != nil ? url.pathExtension : "jpg"
        return "\(url.deletingPathExtension().lastPathComponent)_upscaled.\(ext)"
    }

    private func temporaryCopy() throws -> URL {
        guard let result else { throw UpscaleError.failed }
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: outputName)
        try Upscaler.write(result, to: file, type: outputType, metadataFrom: url)
        return file
    }

    private func saveNew() {
        saving = true
        defer { saving = false }
        do {
            let file = try temporaryCopy()
            guard let folder else { return }
            var destination = folder.appending(path: outputName)
            var number = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                let name = (outputName as NSString).deletingPathExtension
                destination = folder.appending(path: "\(name) \(number).\((outputName as NSString).pathExtension)")
                number += 1
            }
            do {
                try FileManager.default.copyItem(at: file, to: destination)
                onSaved(.created(destination))
                finish()
            } catch {
                // A file opened on its own gives no access to its folder, so let the user choose one.
                message = "Choose where to save it."
                exported = [file]
                showExporter = true
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func replace() {
        saving = true
        defer { saving = false }
        do {
            let file = try temporaryCopy()
            // Write the complete new file first, so a failure leaves the original alone.
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            try data.write(to: url, options: .atomic)
            onSaved(.replaced)
            finish()
        } catch {
            message = "Couldn't replace the original: \(error.localizedDescription) Try Save as New Photo."
        }
    }

    private func saveToFiles() {
        do {
            exported = [try temporaryCopy()]
            showExporter = true
        } catch {
            message = error.localizedDescription
        }
    }

    private func saveToPhotos() {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await FrameTools.saveToPhotos([try temporaryCopy()])
                finish()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
