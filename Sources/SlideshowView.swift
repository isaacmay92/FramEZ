import SwiftUI

struct SlideshowView: View {
    @Environment(\.dismiss) private var dismiss
    let urls: [URL]

    @AppStorage("slideDuration") private var duration = 4.0
    @AppStorage("slideShuffle") private var shuffle = false
    @AppStorage("slideLoop") private var loop = true

    @State private var order: [Int] = []
    @State private var position = 0
    @State private var image: UIImage?
    @State private var playing = true
    @State private var showControls = false
    private let start: Int

    init(urls: [URL], start: Int = 0) {
        self.urls = urls
        self.start = start
    }

    /// Changes to any of these restart the countdown for the current picture.
    private struct Timing: Equatable {
        let position: Int
        let playing: Bool
        let duration: Double
        let ready: Bool
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let image {
                AnimatedImage(image: image)
                    .id(position)
                    .transition(.opacity)
                    .ignoresSafeArea()
            }

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { showControls.toggle() } }
                .gesture(DragGesture(minimumDistance: 30).onEnded { value in
                    if value.translation.height > 100 {
                        dismiss()
                    } else if abs(value.translation.width) > 40 {
                        advance(value.translation.width < 0 ? 1 : -1)
                    }
                })

            if showControls { controls }
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            makeOrder(first: start)
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: shuffle) {
            if order.indices.contains(position) { makeOrder(first: order[position]) }
        }
        .task(id: order.indices.contains(position) ? order[position] : -1) {
            guard order.indices.contains(position) else { return }
            let next = await PhotoImages.load(urls[order[position]], maxPixels: 3000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.6)) { image = next ?? UIImage() }
        }
        .task(id: Timing(position: position, playing: playing, duration: duration, ready: image != nil)) {
            guard playing, image != nil else { return }
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled { advance(1) }
        }
    }

    private var controls: some View {
        VStack {
            HStack {
                Button("Close", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                Spacer()
                Text("\(position + 1) of \(order.count)").font(.headline)
            }
            Spacer()
            VStack(spacing: 14) {
                HStack(spacing: 30) {
                    Button("Previous", systemImage: "backward.fill") { advance(-1) }
                    Button("Play or pause", systemImage: playing ? "pause.fill" : "play.fill") { playing.toggle() }
                    Button("Next", systemImage: "forward.fill") { advance(1) }
                }
                .labelStyle(.iconOnly)
                .font(.title2)

                Text("\(Int(duration)) seconds per photo").font(.subheadline)
                Slider(value: $duration, in: 1...30, step: 1)
                Toggle("Shuffle", isOn: $shuffle)
                Toggle("Loop", isOn: $loop)
            }
            .tint(.blue)
            .foregroundStyle(.white)
            .padding(18)
            .glassEffect(in: .rect(cornerRadius: 28))
        }
        .padding(16)
    }

    private func makeOrder(first: Int) {
        let all = Array(urls.indices)
        if shuffle {
            order = [first] + all.filter { $0 != first }.shuffled()
            position = 0
        } else {
            order = all
            position = first
        }
    }

    private func advance(_ step: Int) {
        guard !order.isEmpty else { return }
        let next = position + step
        if order.indices.contains(next) {
            position = next
        } else if loop {
            position = (next + order.count) % order.count
        } else {
            playing = false
            showControls = true
        }
    }
}

/// UIImageView rather than Image, so GIFs keep moving.
private struct AnimatedImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        view.image = image
    }
}
