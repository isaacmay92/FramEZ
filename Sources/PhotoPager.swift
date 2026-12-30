import SwiftUI
import UIKit

/// Side-by-side swiping between pictures, each with its own pinch and double-tap zoom.
struct PhotoPager: UIViewControllerRepresentable {
    let urls: [URL]
    let revision: Int
    @Binding var index: Int
    var onTap: () -> Void
    var onDrag: (CGFloat) -> Void
    var onDragEnd: (_ distance: CGFloat, _ velocity: CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(
            transitionStyle: .scroll, navigationOrientation: .horizontal,
            options: [.interPageSpacing: 24])
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        pager.view.backgroundColor = .clear
        context.coordinator.show(index, in: pager)
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        let shown = pager.viewControllers?.first as? PhotoPage
        let changed = context.coordinator.revision != revision
        context.coordinator.revision = revision
        if changed || shown == nil || urls.indices.contains(index) && shown?.url != urls[index] {
            context.coordinator.show(index, in: pager)
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PhotoPager
        var revision: Int
        init(_ parent: PhotoPager) {
            self.parent = parent
            revision = parent.revision
        }

        private func page(_ index: Int) -> PhotoPage? {
            guard parent.urls.indices.contains(index) else { return nil }
            let page = PhotoPage(url: parent.urls[index])
            page.coordinator = self
            return page
        }

        func show(_ index: Int, in pager: UIPageViewController) {
            guard let page = page(index) else { return }
            pager.setViewControllers([page], direction: .forward, animated: false)
        }

        private func position(of controller: UIViewController) -> Int? {
            (controller as? PhotoPage).flatMap { parent.urls.firstIndex(of: $0.url) }
        }

        func pageViewController(_ pager: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
            position(of: controller).flatMap { page($0 - 1) }
        }

        func pageViewController(_ pager: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
            position(of: controller).flatMap { page($0 + 1) }
        }

        func pageViewController(_ pager: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard completed, let current = pager.viewControllers?.first,
                  let index = position(of: current) else { return }
            parent.index = index
        }
    }
}

final class PhotoPage: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let url: URL
    weak var coordinator: PhotoPager.Coordinator?
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var laidOutSize: CGSize = .zero

    init(url: URL) {
        self.url = url
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.delegate = self
        scrollView.maximumZoomScale = 8
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(imageView)
        view.addSubview(scrollView)
        view.addSubview(spinner)
        spinner.startAnimating()

        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(singleTap))
        single.require(toFail: double)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(drag))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        [double, single, pan].forEach(scrollView.addGestureRecognizer)

        Task { [weak self, url] in
            let image = await PhotoImages.load(url, maxPixels: 4096)
            guard let self else { return }
            spinner.stopAnimating()
            imageView.image = image ?? UIImage(systemName: "exclamationmark.triangle")
            imageView.tintColor = .secondaryLabel
            laidOutSize = .zero
            view.setNeedsLayout()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        guard view.bounds.size != laidOutSize, let image = imageView.image,
              image.size.width > 0, image.size.height > 0 else { return }
        laidOutSize = view.bounds.size
        scrollView.frame = view.bounds
        scrollView.zoomScale = 1
        let scale = min(view.bounds.width / image.size.width, view.bounds.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        imageView.frame = CGRect(origin: .zero, size: size)
        scrollView.contentSize = size
        center()
        scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
    }

    private func center() {
        let x = max((scrollView.bounds.width - scrollView.contentSize.width) / 2, 0)
        let y = max((scrollView.bounds.height - scrollView.contentSize.height) / 2, 0)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        scrollView.zoomScale = 1
    }

    @objc private func singleTap() { coordinator?.parent.onTap() }

    @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1, animated: true)
            return
        }
        let point = gesture.location(in: imageView)
        let size = CGSize(width: scrollView.bounds.width / 3, height: scrollView.bounds.height / 3)
        scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
    }

    // Swipe down to close, only when not zoomed in.
    @objc private func drag(_ gesture: UIPanGestureRecognizer) {
        let distance = gesture.translation(in: nil).y
        switch gesture.state {
        case .changed: coordinator?.parent.onDrag(max(distance, 0))
        case .ended: coordinator?.parent.onDragEnd(distance, gesture.velocity(in: nil).y)
        case .cancelled, .failed: coordinator?.parent.onDragEnd(0, 0)
        default: break
        }
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: nil)
        return scrollView.zoomScale <= 1.01 && velocity.y > abs(velocity.x)
    }
}
