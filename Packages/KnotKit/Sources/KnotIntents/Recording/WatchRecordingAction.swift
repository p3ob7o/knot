import KnotCore

/// The Watch app's recorder owns recording state and decides whether a request changes it.
enum WatchRecordingAction {
    case start
    case stop

    @discardableResult
    func perform(using recorder: any WatchRecordingControl) async throws(IntentFailure) -> RecordingPressOutcome {
        try await IntentFailure.ports { () async throws(KnotError) in
            switch self {
            case .start: try await recorder.startRecording()
            case .stop: try await recorder.stopRecording()
            }
        }
    }
}
