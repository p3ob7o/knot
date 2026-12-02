import KnotCore
import WatchKit

struct WatchCues: CueEmitter {
    func emit(_ cue: Cue) {
        Task { @MainActor in
            let haptic: WKHapticType =
                switch cue {
                case .recordingLive: .start
                case .saved: .success
                case .couldNotStart: .failure
                case .discarded: .click
                case .stoppedEarly: .stop
                }
            WKInterfaceDevice.current().play(haptic)
        }
    }
}
