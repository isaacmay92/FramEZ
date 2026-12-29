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
    private(set) var frameNumber = 0
    private(set) var frameCount = 0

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
        engine.command("loadfile", source.url.path, "replace")
    }

    func tearDown() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        client?.shutdown()
    }

    private func update(_ name: String, _ value: MPVClient.Value) {
        switch (name, value) {
        case ("time-pos", .number(let n)): if !isScrubbing { currentTime = max(n, 0) }
        case ("duration", .number(let n)): duration = n
        case ("container-fps", .number(let n)): frameRate = n
        case ("estimated-frame-number", .number(let n)): frameNumber = Int(n)
        case ("estimated-frame-count", .number(let n)): frameCount = Int(n)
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

    /// Redraws a paused frame, for example after the screen rotates.
    func redraw() {
        if !isPlaying { engine.command("seek", "0", "relative+exact") }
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
