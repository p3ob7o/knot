import Foundation
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotApp
@testable import KnotCore

@Suite struct RecordingActivityWiringTests {
    @Test(arguments: [false, true])
    func activityFollowsTheMicrophoneAndShowsTheJoinedNote(selfEnded: Bool) async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let state = InMemoryRecordingStateStore()
        let activity = ObservedRecordingActivity(state: state)
        let orphan = CaptureID(uuid: UUID())
        activity.inner.leaveActivity(
            of: orphan, RecordingActivityContent(phase: .recording, startedAt: .distantPast))
        let recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock(), recordingState: state)
        var seams = LiveComposition.Seams.forTests
        seams.recorder = recorder
        let composition = folder.compose(
            shell: ShellPorts(recordingActivity: activity, wrapRecordingState: { _ in state }), seams: seams)
        _ = await composition.runLaunchSequence()

        let environment = composition.environment
        let anchor = try await typeLine("Synthetic note", in: composition)
        _ = try await environment.engine.end(anchor.captureID)
        let states = environment.engine.states()
        let result = try await press(.start, in: environment)
        guard case .started(let recording) = result else {
            Issue.record("The intent did not start a recording.")
            return
        }
        let id = recording.captureID
        #expect(recording.recordingSurface == .intent)
        #expect(recording.noteID == anchor.noteID)
        #expect(activity.inner.activities.keys.sorted() == [id])
        let content = try #require(activity.inner.activities[id])
        #expect(activity.events.first == .started(content, .recording))
        #expect(content.phase == .recording)
        #expect(content.continuesNote)
        let heartbeat = try #require(state.read().heartbeat)
        #expect(content.staleDate == heartbeat.addingTimeInterval(RecordingStateSnapshot.freshness))
        #expect(try await press(.start, in: environment) == .ignored)

        try #require(await recordingHasFrames(id, states: states))
        if selfEnded {
            await recorder.endFromInput(id, ending: .inputLost)
            await SuiteWait.until("the self-ended recording to end its activity") {
                activity.inner.activities.isEmpty
            }
        } else {
            let stop = Press(
                .tap, at: environment.clock.now().addingTimeInterval(RecordingPressRule.accidentalPressWindow))
            _ = try await environment.engine.press(
                stop, recording: CaptureRequest(kind: .voice, surface: .intent), action: .stop)
        }
        let saving = activity.events.first {
            if case .updated(let content, _) = $0 { return content.phase == .saving }
            return false
        }
        guard case .updated(let savingContent, .idle) = saving else {
            Issue.record("Saving was not published after the microphone stopped.")
            return
        }
        #expect(savingContent.continuesNote)
        guard case .ended(let ended, let dismissal) = activity.events.last else {
            Issue.record("The recording did not publish an ending.")
            return
        }
        #expect(ended.phase == .saved)
        #expect(ended.failureCode == (selfEnded ? RecordingEnding.inputLost.rawValue : nil))
        #expect(ended.continuesNote)
        #expect(dismissal == .seconds(selfEnded ? 15 : 4))
    }

    @Test(arguments: [RecordingPhase.idle, .stopping])
    func aSessionThatEndsBeforeStartReturnsNeverShowsRecording(phase: RecordingPhase) async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let state = InMemoryRecordingStateStore()
        let activity = ObservedRecordingActivity(state: state)
        let recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock(), recordingState: state)
        var seams = LiveComposition.Seams.forTests
        seams.recorder = EndedDuringStartRecorder(inner: recorder, state: state, phase: phase)
        let composition = folder.compose(
            shell: ShellPorts(recordingActivity: activity, wrapRecordingState: { _ in state }), seams: seams)
        _ = await composition.runLaunchSequence()

        let environment = composition.environment
        let states = environment.engine.states()
        let result = try await press(.start, in: environment)
        guard case .started(let recording) = result else {
            Issue.record("The engine did not accept the already-ended session.")
            return
        }
        let ended = await SuiteWait.value("the engine to settle the input loss") {
            for await event in states where event.captureID == recording.captureID && event.outcome != .open {
                return true
            }
            return false
        }
        #expect(ended == true)
        #expect(activity.events.isEmpty)
    }

    @Test func aFailedRecorderStartShowsItsErrorWithoutShowingRecording() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let state = InMemoryRecordingStateStore()
        let activity = ObservedRecordingActivity(state: state)
        let recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock(), recordingState: state)
        recorder.failNextStarts(with: .noInputDevice)
        var seams = LiveComposition.Seams.forTests
        seams.recorder = recorder
        let composition = folder.compose(
            shell: ShellPorts(recordingActivity: activity, wrapRecordingState: { _ in state }), seams: seams)
        _ = await composition.runLaunchSequence()

        let error = await #expect(throws: KnotError.self) { try await press(.start, in: composition.environment) }
        #expect(error?.code == KnotError.noInputDevice.code)
        guard case .started(let failed, .idle) = activity.events.first else {
            Issue.record("No failed activity was started.")
            return
        }
        #expect(failed.phase == .failed)
        #expect(failed.failureCode == KnotError.noInputDevice.code.rawValue)
        #expect(activity.events == [.started(failed, .idle), .ended(failed, .seconds(15))])
    }

    @Test(arguments: [false, true])
    func backgroundActivityUnavailableAllowsForegroundRetry(disabled: Bool) async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let state = InMemoryRecordingStateStore()
        let activity = ObservedRecordingActivity(state: state)
        if disabled {
            activity.inner.setEnabled(false)
        } else {
            activity.inner.refuseNextStart(with: .refused("visibility"))
        }
        let lifecycle = FakeLifecycle(inForeground: false)
        let cues = RecordingCueEmitter()
        var seams = LiveComposition.Seams.forTests
        seams.recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock(), cues: cues,
            recordingState: state)
        seams.lifecycle = lifecycle
        let composition = folder.compose(
            shell: ShellPorts(cues: cues, recordingActivity: activity, wrapRecordingState: { _ in state }),
            seams: seams)
        _ = await composition.runLaunchSequence()

        let environment = composition.environment
        let error = await #expect(throws: KnotError.self) { try await press(.start, in: environment) }
        #expect(error?.code == KnotError.appNotInForeground.code)
        #expect(cues.cues == (disabled ? [] : [.recordingLive]))
        #expect(state.read() == .idle)
        if let capture = error?.context.captureID {
            #expect(!FileManager.default.fileExists(atPath: folder.locations.recordingManifest(capture).path))
            #expect(try await environment.notes.capture(capture) == nil)
        }
        lifecycle.send(.cameForward)
        activity.inner.setEnabled(true)
        let retried = try await press(.start, in: environment)
        guard case .started(let recording) = retried else {
            Issue.record("The foreground retry did not start.")
            return
        }
        _ = try await environment.engine.discard(recording.captureID)
        #expect(activity.inner.activities.isEmpty)
        guard case .ended(let ended, let dismissal) = activity.events.last else {
            Issue.record("The discard did not publish an ending.")
            return
        }
        #expect(ended.failureCode == RecordingEnding.discarded.rawValue)
        #expect(dismissal == .seconds(15))
    }

    private func press(_ action: PressAction, in environment: AppEnvironment) async throws(KnotError)
        -> RecordingPressOutcome
    {
        try await environment.engine.press(
            Press(.tap, at: environment.clock.now()), recording: CaptureRequest(kind: .voice, surface: .intent),
            action: action)
    }
}

private final class ObservedRecordingActivity: RecordingActivity {
    enum Event: Equatable, Sendable {
        case started(RecordingActivityContent, RecordingPhase)
        case updated(RecordingActivityContent, RecordingPhase)
        case ended(RecordingActivityContent, Duration)
    }

    let inner = ScriptedRecordingActivity()
    let state: InMemoryRecordingStateStore
    private let observed = Mutex<[Event]>([])
    var events: [Event] { observed.withLock { $0 } }
    var isEnabled: Bool { inner.isEnabled }

    init(state: InMemoryRecordingStateStore) { self.state = state }

    func start(captureID: CaptureID, content: RecordingActivityContent) throws(RecordingActivityError) {
        try inner.start(captureID: captureID, content: content)
        observed.withLock { $0.append(.started(content, state.read().phase)) }
    }

    func update(captureID: CaptureID, _ content: RecordingActivityContent) async {
        observed.withLock { $0.append(.updated(content, state.read().phase)) }
        await inner.update(captureID: captureID, content)
    }

    func end(captureID: CaptureID, _ content: RecordingActivityContent, dismissAfter: Duration) async {
        observed.withLock { $0.append(.ended(content, dismissAfter)) }
        await inner.end(captureID: captureID, content, dismissAfter: dismissAfter)
    }

    func endAll(except captureID: CaptureID?) async -> Int {
        await inner.endAll(except: captureID)
    }
}

private struct EndedDuringStartRecorder: Recorder {
    let inner: ScriptedRecorder
    let state: InMemoryRecordingStateStore
    let phase: RecordingPhase

    func prepare() async { await inner.prepare() }

    func start(_ request: RecordingRequest) async throws(KnotError) -> any RecordingSession {
        let session = try await inner.start(request)
        await inner.endFromInput(request.captureID, ending: .inputLost)
        if phase == .stopping {
            state.write(.init(phase: phase, captureID: request.captureID, ownerLaunch: request.launchID))
        }
        return session
    }

    func recoverOrphans(currentLaunch: LaunchID) async throws(KnotError) -> [RecordedAudio] {
        try await inner.recoverOrphans(currentLaunch: currentLaunch)
    }

    func convert(_ recording: RecordedAudio) async throws(KnotError) -> ConvertedRecording {
        try await inner.convert(recording)
    }

    func removeWorkingFile(of capture: CaptureID) async throws(KnotError) {
        try await inner.removeWorkingFile(of: capture)
    }
}
