import AVFoundation
import SwiftUI

@main
struct FramEZApp: App {
    init() {
        Imports.cleanUp()
        // Play sound even when the ring switch is set to silent.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            StartView()
                .preferredColorScheme(.dark)
        }
    }
}
