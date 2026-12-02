#if DEBUG || KNOT_FAKES
    import KnotCore

    /// A Watch recording for previews, held in memory with its published state.
    public actor FakeWatchRecordingControl: WatchRecordingControl {
        private let clock: any WallClock
        private let ids: any IDGenerator
        private let recordingState: any RecordingStateStore
        private let launchID: LaunchID
        private var active: CaptureState?

        public init(clock: any WallClock, ids: any IDGenerator, recordingState: any RecordingStateStore) {
            self.clock = clock
            self.ids = ids
            self.recordingState = recordingState
            self.launchID = ids.make()
        }

        public func startRecording() async throws(KnotError) -> RecordingPressOutcome {
            guard active == nil else { return .ignored }
            let now = clock.now()
            let state = CaptureState(
                captureID: ids.make(), kind: .voice, noteID: nil, outcome: .open,
                path: .inbox(KnotError.storeNotOpen.code),
                durableRevision: 0, liveSince: now)
            active = state
            recordingState.write(
                RecordingStateSnapshot(
                    phase: .recording, captureID: state.captureID, startedAt: now, heartbeat: now, ownerLaunch: launchID
                ))
            return .started(state)
        }

        public func stopRecording() async throws(KnotError) -> RecordingPressOutcome {
            guard var state = active else { return .ignored }
            active = nil
            recordingState.write(.idle)
            state.outcome = .stored
            state.liveSince = nil
            return .stopped(state)
        }
    }
#endif
