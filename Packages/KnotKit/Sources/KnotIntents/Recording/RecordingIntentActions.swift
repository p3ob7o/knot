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
