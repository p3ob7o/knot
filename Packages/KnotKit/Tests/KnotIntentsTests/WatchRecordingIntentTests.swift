import AppIntents
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotIntents

@Suite struct WatchRecordingIntentTests {
    @Test("repeating-start-or-stop-recording-changes-nothing", .tags(.named))
    func repeatingWatchActions() async throws {
        let rig = IntentRig()
        defer { rig.remove() }
        let environment = rig.environment
        let recorder = try #require(environment.watchRecording as? FakeWatchRecordingControl)
        let state = environment.recordingState

        #expect(try await WatchRecordingAction.stop.perform(using: recorder) == .ignored)
        let start = try await WatchRecordingAction.start.perform(using: recorder)
        guard case .started(let capture) = start else {
            Issue.record("The Watch recorder did not start")
            return
        }
        let recording = state.read()
        #expect(recording.phase == .recording)
        #expect(recording.captureID == capture.captureID)
        #expect(try await WatchRecordingAction.start.perform(using: recorder) == .ignored)
        #expect(state.read() == recording)

        let stop = try await WatchRecordingAction.stop.perform(using: recorder)
        guard case .stopped(let stopped) = stop else {
            Issue.record("The Watch recorder did not stop")
            return
        }
        #expect(stopped.captureID == capture.captureID)
        #expect(state.read() == .idle)
        #expect(try await WatchRecordingAction.stop.perform(using: recorder) == .ignored)
        #expect(state.read() == .idle)
    }

    @Test(arguments: [WatchRecordingAction.start, .stop])
    func missingWatchPortThrowsTypedError(_ action: WatchRecordingAction) async {
        await #expect(throws: IntentFailure(.knot(KnotError.portUnavailable))) {
            try await action.perform(using: UnavailableWatchRecordingControl())
        }
    }

    #if os(watchOS)
        @Test("intent-accessor-fails-typed-when-nothing-registered", .tags(.named))
        func watchIntentsFailWhenNothingIsRegistered() async {
            let empty = AppDependencyManager()
            let unavailable = IntentFailure(.knot(KnotError.portUnavailable))
            await #expect(throws: unavailable) {
                try await performWithoutDonation(StartRecordingIntent(manager: empty))
            }
            await #expect(throws: unavailable) { try await performWithoutDonation(StopRecordingIntent(manager: empty)) }
        }

        @Test func watchIntentsOnlyRunInTheApp() {
            let intents: [any AppIntent.Type] = [StartRecordingIntent.self, StopRecordingIntent.self]
            for intent in intents {
                #expect(intent.allowedExecutionTargets == [.main])
                #expect(!(intent is any AudioRecordingIntent.Type))
            }
            #expect(StartRecordingIntent.supportedModes == [.foreground(.immediate)])
            #expect(StopRecordingIntent.supportedModes == .background)
        }

        @Test func watchIntentsUseThePreviewRecorderWithoutAnEngine() async throws {
            let rig = IntentRig(engine: { _, _ in UnavailableCaptureEngine() })
            defer { rig.remove() }
            let start = StartRecordingIntent(manager: rig.manager)
            let stop = StopRecordingIntent(manager: rig.manager)
            let state = rig.environment.recordingState
            let before = try await rig.store.cursor()

            try await performWithoutDonation(stop)
            #expect(state.read() == .idle)
            try await performWithoutDonation(start)
            let recording = state.read()
            #expect(recording.phase == .recording)
            #expect(recording.captureID != nil)
            try await performWithoutDonation(start)
            #expect(state.read() == recording)
            try await performWithoutDonation(stop)
            #expect(state.read() == .idle)
            try await performWithoutDonation(stop)
            #expect(state.read() == .idle)
            try await rig.expectNothingWritten(since: before)
        }
    #endif
}
