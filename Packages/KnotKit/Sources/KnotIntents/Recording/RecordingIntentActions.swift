#if os(iOS) || os(macOS)
    import KnotCore

    func pressRecording(_ action: PressAction, in environment: AppEnvironment) async throws(KnotError)
        -> RecordingPressOutcome
    {
        try await environment.engine.press(
            Press(.tap, at: environment.clock.now()),
            recording: CaptureRequest(kind: .voice, surface: .intent),
            action: action)
    }
#endif

#if os(iOS)
    import Synchronization

    /// One transition per registered intent environment, shared by its starts, stops and toggles.
    /// A concurrent intent returns immediately. Processing after a stored stop runs outside this guard.
    final class RecordingIntentTransition: Sendable {
        private let inFlight = Mutex(false)

        func perform(_ action: () async throws -> RecordingPressOutcome) async throws -> RecordingPressOutcome {
            let acquired = inFlight.withLock { busy in
                guard !busy else { return false }
                busy = true
                return true
            }
            guard acquired else { return .ignored }
            defer { inFlight.withLock { $0 = false } }
            return try await action()
        }
    }
#endif
