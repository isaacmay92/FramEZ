import CoreGraphics
import Libmpv
import UIKit

/// MoltenVK sometimes shrinks the drawable to 1x1, which causes flicker. Ignore that.
/// https://github.com/mpv-player/mpv/pull/13651
final class MetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        // Always report the size of the view. The engine reads this when it starts drawing,
        // and a leftover value leaves the video as a sliver in one corner.
        get {
            let size = CGSize(width: (bounds.width * contentsScale).rounded(),
                              height: (bounds.height * contentsScale).rounded())
            return size.width > 1 && size.height > 1 ? size : super.drawableSize
        }
        set {
            if newValue.width > 1 && newValue.height > 1 { super.drawableSize = newValue }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.sync { super.wantsExtendedDynamicRangeContent = newValue }
            }
        }
    }
}

final class MetalView: UIView {
    override class var layerClass: AnyClass { MetalLayer.self }
    var metalLayer: MetalLayer { layer as! MetalLayer }
}

/// A thin wrapper around libmpv (FFmpeg based), which decodes and draws the video.
final class MPVClient {
    enum Value {
        case number(Double)
        case flag(Bool)
        case text(String)
    }

    let view: MetalView
    var onChange: ((String, Value) -> Void)?
    var onError: ((String) -> Void)?

    private var mpv: OpaquePointer?
    private var usesFallbackList = false
    // Only touched on `queue`.
    private var waiter: CheckedContinuation<Bool, Never>?
    private var waitNumber = 0
    private let queue = DispatchQueue(label: "mpv", qos: .userInitiated)

    @MainActor
    init() {
        view = MetalView(frame: CGRect(x: 0, y: 0, width: 390, height: 220))
        view.isUserInteractionEnabled = false
        view.metalLayer.framebufferOnly = true
        view.metalLayer.backgroundColor = UIColor.black.cgColor

        guard let handle = mpv_create() else { return }
        var window = Int64(Int(bitPattern: Unmanaged.passUnretained(view.metalLayer).toOpaque()))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &window)
        let options = [
            ("vo", "gpu-next"), ("gpu-api", "vulkan"), ("gpu-context", "moltenvk"),
            ("hwdec", "videotoolbox"),   // hardware decoding, with software fallback
            ("keep-open", "yes"),        // stay on the last frame at the end
            ("hr-seek", "yes"),
            ("subs-match-os-language", "yes"), ("subs-fallback", "yes"),
        ]
        for (name, value) in options {
            mpv_set_option_string(handle, name, value)
        }
        guard mpv_initialize(handle) >= 0 else {
            mpv_terminate_destroy(handle)
            return
        }
        mpv = handle

        for name in ["time-pos", "duration", "container-fps", "video-params/dw", "video-params/dh",
                     "video-params/rotate"] {
            mpv_observe_property(handle, 0, name, MPV_FORMAT_DOUBLE)
        }
        mpv_observe_property(handle, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 0, "video-codec", MPV_FORMAT_STRING)

        mpv_set_wakeup_callback(handle, { context in
            guard let context else { return }
            Unmanaged<MPVClient>.fromOpaque(context).takeUnretainedValue().wake()
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Must be called before the client is released.
    @MainActor
    func shutdown() {
        guard let handle = mpv else { return }
        mpv = nil
        onChange = nil
        onError = nil
        mpv_set_wakeup_callback(handle, nil, nil)
        let view = self.view
        // Off the main thread: mpv may need the main thread while it closes the video output.
        queue.async {
            mpv_terminate_destroy(handle)
            DispatchQueue.main.async { _ = view }
        }
    }

    /// Commands are asynchronous so the interface never waits on the decoder.
    func command(_ args: String...) {
        guard let mpv else { return }
        withCArguments(args) { pointer in
            _ = mpv_command_async(mpv, 0, pointer)
        }
    }

    func set(_ name: String, _ value: String) {
        command("set", name, value)
    }

    /// mpv only measures the view when its video output starts, so restart the output after a
    /// resize. Changing the `vo` option does that and returns to the same frame. Both values
    /// use gpu-next; they differ only so that mpv sees a change.
    func restartVideoOutput() {
        usesFallbackList.toggle()
        set("vo", usesFallbackList ? "gpu-next,gpu" : "gpu-next")
    }

    /// Runs a seek or load and waits until the picture is ready. False if it didn't happen.
    func runAndWait(_ args: [String]) async -> Bool {
        guard let handle = mpv else { return false }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                drainEvents(handle)  // don't mistake an older event for ours
                finishWait(false)
                waiter = continuation
                waitNumber += 1
                let number = waitNumber
                withCArguments(args) { pointer in
                    _ = mpv_command_async(handle, 0, pointer)
                }
                queue.asyncAfter(deadline: .now() + 30) { [weak self] in
                    if self?.waitNumber == number { self?.finishWait(false) }
                }
            }
        }
    }

    private func finishWait(_ ready: Bool) {
        waiter?.resume(returning: ready)
        waiter = nil
    }

    /// The current frame at the video's own resolution, without subtitles or zoom.
    func captureFrame() async -> CGImage? {
        guard let handle = mpv else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                var result = mpv_node()
                let status = withCArguments(["screenshot-raw", "video"]) { pointer in
                    mpv_command_ret(handle, pointer, &result)
                }
                guard status >= 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { mpv_free_node_contents(&result) }
                continuation.resume(returning: Self.image(from: result))
            }
        }
    }

    private func withCArguments<T>(_ args: [String], _ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> T) -> T {
        let copies = args.map { strdup($0) }
        defer { copies.forEach { free($0) } }
        var pointers: [UnsafePointer<CChar>?] = copies.map { $0.map { UnsafePointer($0) } }
        pointers.append(nil)
        return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }

    private static func image(from node: mpv_node) -> CGImage? {
        guard node.format == MPV_FORMAT_NODE_MAP, let list = node.u.list?.pointee else { return nil }
        var width = 0, height = 0, stride = 0
        var data: Data?
        for i in 0..<Int(list.num) {
            guard let key = list.keys[i] else { continue }
            let value = list.values[i]
            switch String(cString: key) {
            case "w": width = Int(value.u.int64)
            case "h": height = Int(value.u.int64)
            case "stride": stride = Int(value.u.int64)
            case "data":
                if let bytes = value.u.ba?.pointee, let base = bytes.data {
                    data = Data(bytes: base, count: Int(bytes.size))
                }
            default: break
            }
        }
        guard width > 0, height > 0, let data, let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bgr0 = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bgr0,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private func wake() {
        guard let handle = mpv else { return }
        queue.async { [weak self] in self?.drainEvents(handle) }
    }

    private func drainEvents(_ handle: OpaquePointer) {
        while let event = mpv_wait_event(handle, 0), event.pointee.event_id != MPV_EVENT_NONE {
            switch event.pointee.event_id {
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let data = event.pointee.data else { break }
                let property = data.assumingMemoryBound(to: mpv_event_property.self).pointee
                guard let raw = property.data else { break }
                let name = String(cString: property.name)
                let value: Value
                if property.format == MPV_FORMAT_DOUBLE {
                    value = .number(raw.assumingMemoryBound(to: Double.self).pointee)
                } else if property.format == MPV_FORMAT_FLAG {
                    value = .flag(raw.assumingMemoryBound(to: Int32.self).pointee != 0)
                } else if property.format == MPV_FORMAT_STRING,
                          let text = raw.assumingMemoryBound(to: UnsafeMutablePointer<CChar>?.self).pointee {
                    value = .text(String(cString: text))
                } else {
                    break
                }
                DispatchQueue.main.async { [weak self] in self?.onChange?(name, value) }
            case MPV_EVENT_PLAYBACK_RESTART:
                finishWait(true)
            case MPV_EVENT_END_FILE:
                guard let data = event.pointee.data else { break }
                let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                if end.error < 0 {
                    let message = String(cString: mpv_error_string(end.error))
                    DispatchQueue.main.async { [weak self] in self?.onError?(message) }
                }
            default:
                break
            }
        }
    }
}
