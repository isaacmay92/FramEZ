import SwiftUI
import UniformTypeIdentifiers

struct UpscaleView: View {
    enum Outcome {
        case replaced
        case created(URL)
    }

    @Environment(\.dismiss) private var dismiss
    let url: URL
    let onSaved: (Outcome) -> Void

    @State private var working: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var result: CGImage?
    @State private var preview: UIImage?
    @State private var original: UIImage?
    @State private var showOriginal = false
    @State private var saving = false
    @State private var confirmReplace = false
    @State private var exported: [URL] = []
    @State private var showExporter = false
    @State private var message: String?

    /// Photos picked from the library are temporary copies, so there is no folder to save into.
    private var isImport: Bool { url.path.contains("/Imported/") }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                picture
                if let message {
                    Text(message).font(.footnote).multilineTextAlignment(.center)
                }
                if result != nil {
                    saveButtons
                } else if working != nil {
                    ProgressView(value: progress) {
                        Text("Upscaling… \(Int(progress * 100))%")
                    }
                    Text("Keep the app open. Large photos can take several minutes.")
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
        .sheet(isPresented: $showExporter) {
            FileExporter(files: exported) { saved in
                showExporter = false
                if saved { dismiss() }
            }
            .ignoresSafeArea()
        }
        .confirmationDialog("Replace the original photo?", isPresented: $confirmReplace, titleVisibility: .visible) {
            Button("Replace Original", role: .destructive) { replace() }
        } message: {
            Text("The original file is overwritten and can't be recovered.")
        }
    }

    private var picture: some View {
        Group {
            if let image = showOriginal ? original : (preview ?? original) {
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
            ForEach([2, 4], id: \.self) { scale in
                let width = Int(size.width) * scale, height = Int(size.height) * scale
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
        VStack(spacing: 10) {
            Toggle("Show original", isOn: $showOriginal)
            if !isImport {
                Button { saveNew() } label: { Text("Save as New Photo").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
                if Upscaler.writableType(of: url) != nil {
                    Button(role: .destructive) { confirmReplace = true } label: {
                        Text("Replace Original").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                }
            }
            Button { saveToPhotos() } label: { Text("Save to Photos").frame(maxWidth: .infinity) }
                .buttonStyle(.glass)
        }
        .disabled(saving)
    }

    private func start(_ scale: Int) {
        message = nil
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        let url = self.url
        working = Task {
            let job = Task.detached(priority: .userInitiated) {
                try Upscaler.upscale(url, scale: scale) { value in
                    Task { @MainActor in progress = value }
                }
            }
            do {
                let image = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                preview = await UIImage(cgImage: image).byPreparingThumbnail(
                    ofSize: fitted(image, longSide: 2500))
                result = image
            } catch is CancellationError {
            } catch {
                message = error.localizedDescription
            }
            working = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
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
            let folder = url.deletingLastPathComponent()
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
                dismiss()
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
            dismiss()
        } catch {
            message = "Couldn't replace the original: \(error.localizedDescription) Try Save as New Photo."
        }
    }

    private func saveToPhotos() {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await FrameTools.saveToPhotos([try temporaryCopy()])
                dismiss()
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
