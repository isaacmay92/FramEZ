import Observation
import UIKit

@MainActor
@Observable
final class PlayerModel {
    static let speeds: [Double] = [0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4]

    let source: VideoSource
    // Created on first use: SwiftUI can build spare models that are never shown.
    @ObservationIgnored private var client: MPVClient?
    var engine: MPVClient {
        if let client { return client }
        let new = MPVClient()
        client = new
        return new
    }

    private(set) var videoSize: CGSize = .zero
    private(set) var duration: Double = 0
    private(set) var frameRate: Double = 0
    private(set) var codec = ""
    private(set) var isPlaying = false
    private(set) var errorText: String?
    private(set) var currentTime: Double = 0
    private(set) var frameTimes: [Double] = []
    private(set) var countingFrames = false
    private(set) var swipingFrames = false

    var loops = false {
        didSet { engine.set("loop-file", loops ? "inf" : "no") }
    }
    var speed: Double = 1 {
        didSet { engine.set("speed", "\(speed)") }
    }

    private(set) var frameMode = false
    /// Bookmarked frames, saved losslessly as soon as they are marked. Keyed by milliseconds.
    private(set) var marked: [Int: URL] = [:]

    @ObservationIgnored private var rawWidth = 0.0
    @ObservationIgnored private var rawHeight = 0.0
    @ObservationIgnored private var rotation = 0.0
    @ObservationIgnored private var atEnd = false
    @ObservationIgnored private var isScrubbing = false
    @ObservationIgnored private var resumeAfterScrub = false
    @ObservationIgnored private var outputSize: CGSize = .zero
    @ObservationIgnored private var wantsLoad = false
    @ObservationIgnored private var swipeStartFrame = 0
    @ObservationIgnored private var swipeStartTime = 0.0
    @ObservationIgnored private var swipeOffset = 0
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    var timeKey: Int { Int((currentTime * 1000).rounded()) }

    init(source: VideoSource) {
        self.source = source
    }

    func load() {
        engine.onChange = { [weak self] name, value in
            MainActor.assumeIsolated { self?.update(name, value) }
        }
        engine.onError = { [weak self] message in
            MainActor.assumeIsolated { self?.errorText = message }
        }
        // iOS doesn't allow GPU drawing in the background, so switch the picture off there.
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.engine.set("pause", "yes")
                    self?.engine.set("vid", "no")
                }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.engine.set("vid", "auto") }
            },
        ]
        // Wait until the view has its real size before the engine starts drawing.
        wantsLoad = true
        startIfReady()
        countFrames()
    }

    /// Called whenever the video view gets a new size.
    func viewResized() {
        let size = engine.view.metalLayer.drawableSize
        guard size != outputSize else { return }
        let isFirst = outputSize == .zero
        outputSize = size
        if wantsLoad {
            startIfReady()
        } else if !isFirst {
            engine.restartVideoOutput()
        }
    }

    private func startIfReady() {
        guard wantsLoad, outputSize != .zero else { return }
        wantsLoad = false
        engine.command("loadfile", source.url.path, "replace")
    }

    private func countFrames() {
        countingFrames = true
        let url = source.url
        indexTask = Task { [weak self] in
            let reader = Task.detached(priority: .utility) { FrameIndex.times(of: url) }
            let times = await withTaskCancellationHandler {
                await reader.value
            } onCancel: {
                reader.cancel()
            }
            guard !Task.isCancelled else { return }
            self?.frameTimes = times
            self?.countingFrames = false
        }
    }

    /// Zero-based number of the frame on screen.
    var frameIndex: Int {
        if frameTimes.isEmpty { return Int((currentTime * frameRate).rounded()) }
        return FrameIndex.nearest(to: currentTime, in: frameTimes)
    }

    var frameLabel: String {
        if countingFrames { return "Counting frames…" }
        // Without a frame list the number can only be worked out from the frame rate.
        if frameTimes.isEmpty { return "Frame about \(frameIndex + 1)" }
        return "Frame \(frameIndex + 1) of \(frameTimes.count)"
    }

    // MARK: Swiping across the picture

    func beginSwipe() {
        engine.set("pause", "yes")
        isScrubbing = true
        swipingFrames = true
        swipeStartFrame = frameIndex
        swipeStartTime = currentTime
        swipeOffset = 0
    }

    /// `offset` is the number of frames from where the swipe began.
    func swipe(by offset: Int) {
        guard swipingFrames, offset != swipeOffset else { return }
        swipeOffset = offset
        let time: Double
        let target: Double
        if frameTimes.isEmpty {
            time = min(max(swipeStartTime + Double(offset) / max(frameRate, 1), 0), duration)
            target = time
        } else {
            let index = min(max(swipeStartFrame + offset, 0), frameTimes.count - 1)
            time = frameTimes[index]
            // mpv shows the first frame no earlier than 5 ms before the target.
            target = time + 0.0045
        }
        currentTime = max(time, 0)
        engine.command("seek", String(format: "%.6f", max(target, 0)), "absolute+exact")
    }

    func endSwipe() {
        swipingFrames = false
        isScrubbing = false
    }

    func tearDown() {
        indexTask?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        client?.shutdown()
    }

    private func update(_ name: String, _ value: MPVClient.Value) {
        switch (name, value) {
        case ("time-pos", .number(let n)): if !isScrubbing { currentTime = max(n, 0) }
        case ("duration", .number(let n)): duration = n
        case ("container-fps", .number(let n)): frameRate = n
        case ("video-params/dw", .number(let n)): rawWidth = n; updateSize()
        case ("video-params/dh", .number(let n)): rawHeight = n; updateSize()
        case ("video-params/rotate", .number(let n)): rotation = n; updateSize()
        case ("pause", .flag(let paused)): isPlaying = !paused
        case ("eof-reached", .flag(let end)): atEnd = end
        case ("video-codec", .text(let text)): codec = text
        default: break
        }
    }

    private func updateSize() {
        guard rawWidth > 0, rawHeight > 0 else { return }
        let sideways = Int(rotation) % 180 != 0
        let size = sideways ? CGSize(width: rawHeight, height: rawWidth) : CGSize(width: rawWidth, height: rawHeight)
        if size != videoSize { videoSize = size }
    }

    // MARK: Playback

    func togglePlay() {
        if isPlaying && !atEnd {
            engine.set("pause", "yes")
        } else {
            if atEnd { engine.command("seek", "0", "absolute") }
            engine.set("pause", "no")
        }
    }

    func skip(_ seconds: Double) {
        engine.command("seek", "\(seconds)", "relative+exact")
    }

    func seek(to seconds: Double) {
        currentTime = seconds
        engine.command("seek", "\(seconds)", "absolute+exact")
    }

    func scrub(to seconds: Double) {
        if !isScrubbing {
            isScrubbing = true
            resumeAfterScrub = isPlaying
            engine.set("pause", "yes")
        }
        currentTime = seconds
        engine.command("seek", "\(seconds)", "absolute+keyframes")
    }

    func endScrub() {
        engine.command("seek", "\(currentTime)", "absolute+exact")
        isScrubbing = false
        if resumeAfterScrub { engine.set("pause", "no") }
    }

    // MARK: Frames

    func enterFrameMode() {
        engine.set("pause", "yes")
        frameMode = true
    }

    func exitFrameMode() {
        frameMode = false
    }

    func step(forward: Bool) {
        engine.command(forward ? "frame-step" : "frame-back-step")
    }

    func toggleMark() async throws {
        let key = timeKey
        if marked[key] != nil {
            marked[key] = nil
            return
        }
        marked[key] = try await captureCurrent(format: .png)
    }

    func clearMarks() {
        marked = [:]
    }

    func captureCurrent(format: ImageFormat) async throws -> URL {
        let time = currentTime
        guard let image = await engine.captureFrame() else { throw FrameError.captureFailed }
        return try FrameTools.write(image, name: FrameTools.fileName(source.name, time: time), format: format)
    }
}
