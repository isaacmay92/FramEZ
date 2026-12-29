import AVFoundation
import SwiftUI

@main
struct FramEZApp: App {
    @State private var library = Library()

    init() {
        // Play sound even when the ring switch is set to silent.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(library)
                .preferredColorScheme(.dark)
        }
    }
}
