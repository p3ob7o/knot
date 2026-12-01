#if os(iOS) || os(macOS)
    import Foundation
    import KnotCore

    /// Serializes presses made by these intents. The engine still owns the press rule and its
    /// start/stop transitions. Never hold the gate while waiting for confirmation or processing.
    actor RecordingIntentPresses {
        private var pressing = false

        enum Direction: Sendable {
            case start, stop, toggle
        }

        func press(
            _ direction: Direction, in environment: AppEnvironment,
            startAllowed: @Sendable () -> Bool = { true }
        ) async throws(KnotError) -> RecordingPressOutcome {
            guard !pressing else { return .ignored }
            pressing = true
            defer { pressing = false }

            // A directional intent cannot safely turn a press into start-only or stop-only
            // until the shell supplies its recorder's state. Never treat that port as idle.
            if direction != .toggle, environment.recordingState is UnavailableRecordingStateStore {
                throw KnotError.portUnavailable
            }

            let now = environment.clock.now()
            let snapshot = environment.recordingState.read()
            let phase: RecordingPhase =
                if snapshot.ownerPID == ProcessInfo.processInfo.processIdentifier {
                    snapshot.phase
                } else {
                    .idle
                }

            var kind: SegmentKind = .voice
            switch (direction, phase) {
            case (.start, .idle), (.toggle, .idle):
                guard startAllowed() else { throw KnotError.appNotInForeground }
            case (.stop, .recording), (.toggle, .recording):
                // The engine rejects a non-voice request on its start path. If the recording
                // ends between this snapshot and press, a stop must never open the microphone.
                if direction == .stop || !startAllowed() { kind = .typed }
            case (.toggle, .starting), (.toggle, .stopping):
                // Defer this decision to the engine as well, even during transitions.
                if !startAllowed() { kind = .typed }
            default:
                return .ignored
            }

            do {
                return try await environment.engine.press(
                    Press(.tap, at: now), recording: CaptureRequest(kind: kind, surface: .intent))
            } catch  where kind != .voice && error.code == KnotError.illegalTransition.code {
                return .ignored
            }
        }
    }
#endif
