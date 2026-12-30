import AVFoundation
import SwiftUI
import UIKit

/// A native scroll view does the zooming, so zoom and position stay put while the video plays.
final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
    let content: MetalView
    var onResize: (() -> Void)?
    var videoSize: CGSize = .zero {
        didSet { if videoSize != oldValue { setNeedsLayout() } }
    }
    private var laidOutBounds: CGSize = .zero
    private var laidOutVideo: CGSize = .zero

    init(content: MetalView) {
        self.content = content
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 12
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Only reset when the screen rotates or a video loads, never while zooming or panning.
        guard bounds.size != laidOutBounds || videoSize != laidOutVideo,
              bounds.width > 0, bounds.height > 0 else { return }
        laidOutBounds = bounds.size
        laidOutVideo = videoSize
        zoomScale = 1
        let fit = videoSize.width > 0
            ? AVMakeRect(aspectRatio: videoSize, insideRect: CGRect(origin: .zero, size: bounds.size)).size
            : bounds.size
        // Draw at the video's full resolution so zooming in stays sharp.
        let screen = window?.screen.scale ?? 3
        let native = videoSize.width / max(fit.width, 1)
        let limit = 4096 / max(fit.width, fit.height, 1)
        let scale = min(max(screen, native), limit)
        content.frame = CGRect(origin: .zero, size: fit)
        content.contentScaleFactor = scale
        content.metalLayer.drawableSize = CGSize(width: fit.width * scale, height: fit.height * scale)
        contentSize = fit
        centerContent()
        contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        onResize?()
    }

    private func centerContent() {
        let x = max((bounds.width - contentSize.width) / 2, 0)
        let y = max((bounds.height - contentSize.height) / 2, 0)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerContent() }

    func toggleZoom(at point: CGPoint) {
        if zoomScale > 1.01 {
            setZoomScale(1, animated: true)
            return
        }
        let size = content.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let fill = max(bounds.width / size.width, bounds.height / size.height)
        let scale = min(max(fill, 2.5), maximumZoomScale)
        let width = bounds.width / scale
        let height = bounds.height / scale
        zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), animated: true)
    }
}

enum SwipePhase {
    case began
    case moved(frames: Int)
    case ended
}

struct ZoomPlayerView: UIViewRepresentable {
    let content: MetalView
    let videoSize: CGSize
    var onResize: () -> Void
    var swipeEnabled: Bool
    var onSwipe: (SwipePhase) -> Void
    var onTap: () -> Void
    var onDrag: (CGFloat) -> Void
    var onDragEnd: (_ distance: CGFloat, _ velocity: CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ZoomScrollView {
        let view = ZoomScrollView(content: content)
        view.onResize = onResize

        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap))
        single.require(toFail: double)
        let drag = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.drag))
        drag.maximumNumberOfTouches = 1
        drag.delegate = context.coordinator
        // Sideways swipe steps frames. When zoomed in, a swipe pans, so hold first and then slide.
        let swipe = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.swipe))
        swipe.maximumNumberOfTouches = 1
        swipe.delegate = context.coordinator
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.hold))
        hold.minimumPressDuration = 0.3
        hold.delegate = context.coordinator
        context.coordinator.dismissPan = drag
        context.coordinator.swipePan = swipe
        context.coordinator.holdPress = hold
        [double, single, drag, swipe, hold].forEach(view.addGestureRecognizer)
        context.coordinator.scrollView = view
        return view
    }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
        view.videoSize = videoSize
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ZoomPlayerView
        weak var scrollView: ZoomScrollView?

        weak var dismissPan: UIPanGestureRecognizer?
        weak var swipePan: UIPanGestureRecognizer?
        weak var holdPress: UILongPressGestureRecognizer?
        private var holding = false
        private var holdStart: CGFloat = 0
        private var lastFrames = 0
        private let pointsPerFrame: CGFloat = 10 / 0.72  // 28% fewer frames per swipe
        private let haptic = UISelectionFeedbackGenerator()

        init(_ parent: ZoomPlayerView) { self.parent = parent }

        @objc func swipe(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began: startStepping()
            case .changed: move(gesture.translation(in: nil).x)
            case .ended, .cancelled, .failed: parent.onSwipe(.ended)
            default: break
            }
        }

        @objc func hold(_ gesture: UILongPressGestureRecognizer) {
            let x = gesture.location(in: nil).x
            switch gesture.state {
            case .began:
                holding = true
                holdStart = x
                scrollView?.panGestureRecognizer.isEnabled = false
                startStepping()
            case .changed:
                move(x - holdStart)
            case .ended, .cancelled, .failed:
                holding = false
                scrollView?.panGestureRecognizer.isEnabled = true
                parent.onSwipe(.ended)
            default:
                break
            }
        }

        private func startStepping() {
            lastFrames = 0
            haptic.selectionChanged()
            parent.onSwipe(.began)
        }

        private func move(_ distance: CGFloat) {
            let frames = Int(distance / pointsPerFrame)
            guard frames != lastFrames else { return }
            lastFrames = frames
            haptic.selectionChanged()
            parent.onSwipe(.moved(frames: frames))
        }

        @objc func singleTap() { parent.onTap() }

        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            scrollView.toggleZoom(at: gesture.location(in: scrollView.content))
        }

        // Swipe down to close, only when not zoomed in.
        @objc func drag(_ gesture: UIPanGestureRecognizer) {
            // Measured in the window because the view itself moves during the drag.
            let distance = gesture.translation(in: nil).y
            switch gesture.state {
            case .changed: parent.onDrag(max(distance, 0))
            case .ended: parent.onDragEnd(distance, gesture.velocity(in: nil).y)
            case .cancelled, .failed: parent.onDragEnd(0, 0)
            default: break
            }
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let scrollView else { return false }
            if gesture === holdPress { return parent.swipeEnabled }
            guard !holding, let pan = gesture as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: nil)
            let zoomedOut = scrollView.zoomScale <= 1.01
            if pan === swipePan {
                return parent.swipeEnabled && zoomedOut && abs(velocity.x) > abs(velocity.y)
            }
            return zoomedOut && velocity.y > abs(velocity.x)
        }

        func gestureRecognizer(
            _ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { !(other is UITapGestureRecognizer) }
    }
}
