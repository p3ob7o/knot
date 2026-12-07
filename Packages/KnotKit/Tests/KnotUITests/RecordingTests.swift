import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import KnotUI
import Synchronization
import Testing

private let endingExplanations: [(RecordingEndReason?, String?)] = [
    (.limitReached, "Recording reached the 30-minute limit."),
    (.interrupted, "Recording was interrupted."),
    (.inputLost, "Recording stopped because the microphone became unavailable."),
    (.diskFull, "Recording stopped because storage was full."),
    (.writeFailed, "Recording stopped because Knot couldn’t write more audio."),
    (.recovered, "Recording was recovered after Knot closed unexpectedly."),
    (.unknown("future"), nil),
    (nil, nil),
]

/// The record control on a capture surface, with the scripted recorder of `.preview`: no test
/// opens a microphone.
@MainActor
@Suite struct RecordingTests {
    @Test func voiceOverAnnouncesTheStartAndTheStopAndNothingBetween() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture(surface: .macPanel)
        await model.refresh()

        // A hold is exempt from the accidental-press rule.
        model.press(.holdStart)
        #expect(model.recording == .starting)
        await settled(model)
        guard case .recording(let id) = model.recording else {
            Issue.record("No recording started: \(String(describing: model.problem))")
            return
        }
        #expect(rig.announcer.heard == [.recordingStarted])
        // While it runs, the field takes no typing, and nothing more is said.
        #expect(!model.fieldAcceptsTyping)
        model.fieldChanged("ignored")
        #expect(model.fieldText.isEmpty)
        await model.refresh()
        #expect(rig.announcer.heard == [.recordingStarted])

        model.press(.holdRelease)
        await settled(model)
        #expect(model.recording == .idle)
        #expect(rig.announcer.heard == [.recordingStarted, .recordingStopped])
        #expect(model.fieldAcceptsTyping)
        let stored = try await rig.environment.notes.segment(SegmentID(id))
        #expect(stored?.kind == .voice)
    }

    @Test(arguments: [false, true])
    func aFailedStopAnnouncesThatTheRecordingCouldNotBeSaved(throwsOnStop: Bool) async {
        let rig = StoreRig()
        rig.environment.engine = FailedStopEngine(
            id: rig.ids.make(), liveSince: rig.clock.now(), throwsOnStop: throwsOnStop)
        let timer = ManualRecordingClock()
        let model = NoteViewModel(
            environment: rig.environment, context: rig.context(), announcer: rig.announcer, recordingClock: timer.clock)
        model.toggleRecording()
        await settled(model)
        model.toggleRecording()
        await settled(model)
        #expect(model.recordingOutcome == .saveFailed)
        #expect(rig.announcer.heard == [.recordingStarted, .recordingSaveFailed])
        #expect(Announcement.recordingSaveFailed.text == "Knot couldn’t finish saving the recording.")
    }

    @Test func aRecordingStartedByAnotherSurfaceDisablesTheFieldAndCanBeStoppedHere() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let clock = FakeClock()
        let timer = ManualRecordingClock()
        let engine = ObservedCaptureEngine(rig.environment.engine)
        var environment = rig.environment
        environment.engine = engine
        environment.clock = clock
        let model = NoteViewModel(
            environment: environment, context: rig.context, announcer: rig.announcer, recordingClock: timer.clock)
        let observing = Task { await model.observeRecordings() }
        defer { observing.cancel() }
        await waitForRecordingUpdate { engine.isObserving }
        try #require(engine.isObserving)

        let outcome = try await rig.environment.engine.press(
            Press(.tap, at: clock.now()), recording: CaptureRequest(kind: .voice, surface: .control))
        guard case .started(let state) = outcome else {
            Issue.record("The control did not start a recording")
            return
        }
        await waitForRecordingUpdate { model.recording == .recording(state.captureID) }
        try #require(model.recording == .recording(state.captureID))
        #expect(model.recordingElapsed != nil)
        #expect(!model.fieldAcceptsTyping)
        model.fieldChanged("Typing must wait")
        #expect(model.fieldText.isEmpty)
        #expect(model.problem == nil)

        clock.advance(by: 2)
        model.toggleRecording()
        await model.settle()
        #expect(model.recording == .idle)
        #expect(model.recordingOutcome == .saved)
    }

    @Test func anAlreadyLiveRecordingTicksMonotonicallyAndFreezesOnStop() async {
        let rig = StoreRig()
        let timer = ManualRecordingClock()
        let id: CaptureID = rig.ids.make()
        var open = voiceState(id, liveSince: rig.clock.now().addingTimeInterval(-45))
        let engine = RecordingStateEngine(presses: [.stopped(voiceState(id, outcome: .stored))])
        let model = recordingModel(rig, engine: engine, timer: timer)

        engine.publish([open])
        await model.observeRecordings()
        #expect(model.recordingElapsed == .seconds(45))

        timer.advance(by: .seconds(10))
        rig.clock.advance(by: -60)
        open.durableRevision += 1
        engine.publish([open])
        await model.observeRecordings()
        #expect(model.recordingElapsed == .seconds(55))
        #expect(rig.announcer.heard == [.recordingStarted])

        model.toggleRecording()
        #expect(model.recording == .stopping)
        #expect(model.recordingElapsed == .seconds(55))
        timer.advance(by: .seconds(10))
        #expect(model.recordingElapsed == .seconds(55))
        await model.settle()
        #expect(model.recordingElapsed == nil)
    }

    @Test func anOpenCaptureWaitsForALiveTimestampAndClampsClockSkew() async {
        let rig = StoreRig()
        let timer = ManualRecordingClock()
        let engine = RecordingStateEngine()
        let model = recordingModel(rig, engine: engine, timer: timer)
        let id: CaptureID = rig.ids.make()
        engine.publish([voiceState(id)])
        await model.observeRecordings()
        #expect(model.recording == .recording(id))
        #expect(model.recordingElapsed == nil)
        #expect(rig.announcer.heard.isEmpty)

        engine.publish([voiceState(id, liveSince: rig.clock.now().addingTimeInterval(10))])
        await model.observeRecordings()
        #expect(model.recording == .recording(id))
        #expect(model.recordingElapsed == .zero)
        timer.advance(by: .seconds(1))
        #expect(model.recordingElapsed == .seconds(1))

        engine.publish([voiceState(id, liveSince: rig.clock.now().addingTimeInterval(-5))])
        await model.observeRecordings()
        #expect(model.recordingElapsed == .seconds(5))

        let next: CaptureID = rig.ids.make()
        engine.publish([voiceState(id, outcome: .stored), voiceState(next, liveSince: rig.clock.now())])
        await model.observeRecordings()
        #expect(model.recording == .recording(next))
        #expect(model.recordingElapsed == .zero)
        #expect(rig.announcer.heard == [.recordingStarted, .recordingStopped, .recordingStarted])
    }

    @Test(arguments: [false, true])
    func anOpenCaptureWithAStoppedMicrophoneCanBeRetried(previouslyLive: Bool) async {
        let rig = StoreRig()
        let timer = ManualRecordingClock()
        let id: CaptureID = rig.ids.make()
        let engine = RecordingStateEngine(presses: [.stopped(voiceState(id, outcome: .stored))])
        let model = recordingModel(rig, engine: engine, timer: timer)
        if previouslyLive {
            engine.publish([voiceState(id, liveSince: rig.clock.now())])
            await model.observeRecordings()
            timer.advance(by: .seconds(10))
            #expect(model.recordingElapsed == .seconds(10))
        }

        engine.publish([voiceState(id)])
        await model.observeRecordings()
        #expect(model.recording == .recording(id))
        #expect(model.recordingElapsed == nil)
        timer.advance(by: .seconds(10))
        #expect(model.recordingElapsed == nil)
        #expect(rig.announcer.heard == (previouslyLive ? [.recordingStarted] : []))

        model.toggleRecording()
        #expect(model.recording == .stopping)
        await model.settle()
        #expect(model.recording == .idle)
        #expect(model.recordingOutcome == .saved)
    }

    @Test func theLocalRecordingWatchLearnsThatTheMicrophoneStopped() async {
        let rig = StoreRig()
        let timer = ManualRecordingClock()
        let id: CaptureID = rig.ids.make()
        let live = voiceState(id, liveSince: rig.clock.now())
        let engine = RecordingStateEngine(presses: [.started(live), .stopped(voiceState(id, outcome: .stored))])
        let model = recordingModel(rig, engine: engine, timer: timer)
        engine.publish([live, voiceState(id)])
        model.toggleRecording()
        await model.settle()
        await waitForRecordingUpdate { model.recordingElapsed == nil }
        #expect(model.recordingElapsed == nil)
        #expect(model.recording == .recording(id))
        #expect(rig.announcer.heard == [.recordingStarted])
        model.toggleRecording()
        await model.settle()
        #expect(model.recordingOutcome == .saved)
    }

    @Test(arguments: endingExplanations)
    func anObservedEndingExplainsAndAnnouncesWhy(_ reason: RecordingEndReason?, _ explanation: String?) async {
        let rig = StoreRig()
        let timer = ManualRecordingClock()
        let engine = RecordingStateEngine()
        let model = recordingModel(rig, engine: engine, timer: timer)
        let id: CaptureID = rig.ids.make()
        let ended = voiceState(id, outcome: .stored, ending: reason)
        engine.publish([voiceState(id, liveSince: rig.clock.now()), ended, ended])
        await model.observeRecordings()

        let expected = explanation.map { "Saved. \($0)" }
        #expect(model.recording == .idle)
        #expect(model.recordingOutcome == .saved)
        #expect(model.recordingEnding == (explanation == nil ? nil : reason))
        #expect(model.recordingEndingMessage == expected)
        #expect(rig.announcer.heard.map(\.text) == ["Recording", expected ?? "Saved"])
        if explanation != nil {
            await waitForRecordingUpdate { timer.deadline != nil }
            #expect(timer.deadline == .seconds(1))
            timer.advance(by: .seconds(1))
            await waitForRecordingUpdate { model.recordingOutcome == nil }
            #expect(model.recordingOutcome == nil)
            #expect(model.recordingEnding == reason)
            #expect(model.recordingEndingMessage == expected)
            model.dismissRecordingOutcome()
            #expect(model.recordingEnding == nil)
            #expect(model.recordingEndingMessage == nil)
        }
    }

    @Test(arguments: [false, true])
    func aFailedStartKeepsThePreviousEndNotice(dismiss: Bool) async {
        let rig = StoreRig()
        let id: CaptureID = rig.ids.make()
        let next: CaptureID = rig.ids.make()
        let engine = RecordingStateEngine(
            presses: [.started(voiceState(next, liveSince: rig.clock.now()))],
            firstPressError: .microphonePermissionRefused)
        let model = recordingModel(rig, engine: engine, timer: ManualRecordingClock())
        engine.publish([
            voiceState(id, liveSince: rig.clock.now()), voiceState(id, outcome: .stored, ending: .inputLost),
        ])
        await model.observeRecordings()
        let message = model.recordingEndingMessage

        model.toggleRecording()
        await model.settle()
        #expect(model.recordingOutcome == .couldNotStart)
        #expect(model.recordingEnding == .inputLost)
        #expect(model.recordingEndingMessage == message)
        #expect(rig.announcer.heard.last == .recordingCouldNotStart)
        model.dismissProblem()
        #expect(model.recordingEnding == .inputLost)

        if dismiss {
            model.dismissRecordingOutcome()
        } else {
            model.toggleRecording()
            await model.settle()
            #expect(model.recording == .recording(next))
        }
        #expect(model.recordingEnding == nil)
        #expect(model.recordingEndingMessage == nil)
    }

    @Test func anObservedFailureAnnouncesTheEndReasonAndTheSaveFailure() async {
        let rig = StoreRig()
        let engine = RecordingStateEngine()
        let model = recordingModel(rig, engine: engine, timer: ManualRecordingClock())
        let id: CaptureID = rig.ids.make()
        engine.publish([
            voiceState(id, liveSince: rig.clock.now()),
            voiceState(id, outcome: .failed(KnotError.diskFull.code), ending: .diskFull),
        ])
        await model.observeRecordings(announceStart: false)
        let message = "Knot couldn’t finish saving the recording. Recording stopped because storage was full."
        #expect(model.recordingOutcome == .saveFailed)
        #expect(model.recordingEnding == .diskFull)
        #expect(model.recordingEndingMessage == message)
        #expect(rig.announcer.heard.map(\.text) == [message])
    }

    @Test(arguments: endingExplanations)
    func aVoiceSegmentExplainsWhyItsRecordingEnded(_ reason: RecordingEndReason?, _ explanation: String?) throws {
        let rig = StoreRig()
        let date = rig.clock.now()
        let note = Note(id: rig.ids.make(), createdAt: date)
        var segment = try Segment(
            id: rig.ids.make(), noteID: note.id, kind: .voice, origin: .device(rig.device),
            startedAt: date, endedAt: date, text: "Synthetic transcript", textOrigin: .rawTranscript,
            state: .voice(.ready))
        segment.recordingEnding = reason
        let record = NoteRecord(note: note, segments: [segment], storeID: rig.ids.make(), generation: 0)
        let item = try #require(
            SegmentPresenter.items(for: record, assets: [:], thisDevice: rig.device, speech: .ready).first)
        #expect(item.recordingEndingExplanation == explanation)
        if let explanation { #expect(item.accessibilityLabel.contains(explanation)) }
    }

    @Test(arguments: [false, true])
    func aRecordingOutcomeExpiresOnTheInjectedClock(discard: Bool) async throws {
        let rig = StoreRig()
        let timer = ManualRecordingClock()
        let id: CaptureID = rig.ids.make()
        let engine = RecordingStateEngine(presses: [
            .started(voiceState(id, liveSince: rig.clock.now())),
            .stopped(voiceState(id, outcome: discard ? .discardedEmpty : .stored)),
        ])
        let model = recordingModel(rig, engine: engine, timer: timer)
        model.toggleRecording()
        await model.settle()
        #expect(model.recordingElapsed == .zero)
        timer.advance(by: .milliseconds(400))
        #expect(model.recordingElapsed == .milliseconds(400))

        model.toggleRecording()
        #expect(model.recordingElapsed == .milliseconds(400))
        timer.advance(by: .milliseconds(600))
        #expect(model.recordingElapsed == .milliseconds(400))
        await model.settle()
        let duration: Duration = discard ? .seconds(3) : .seconds(1)
        let expected: RecordingOutcome = discard ? .discarded : .saved
        await waitForRecordingUpdate { timer.deadline != nil }
        try #require(timer.deadline == .seconds(1) + duration)
        #expect(model.recordingOutcome == expected)
        timer.advance(by: duration - .milliseconds(50))
        #expect(model.recordingOutcome == expected)
        timer.advance(by: .milliseconds(50))
        await waitForRecordingUpdate { model.recordingOutcome == nil }
        #expect(model.recordingOutcome == nil)
    }

    /// The second tap's time is set by the test, on a clock it moves itself: never by how fast
    /// the test runs (docs/product-spec.md §4.2, a tap stopped within a second is discarded).
    @Test func aTapStoppedWithinASecondIsDiscarded() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let clock = FakeClock()
        let model = rig.capture(pressClock: clock)
        await model.refresh()
        model.toggleRecording()
        await settled(model)
        guard case .recording = model.recording else {
            Issue.record("No recording started: \(String(describing: model.problem))")
            return
        }
        clock.advance(by: 0.5)
        model.toggleRecording()
        await settled(model)
        #expect(model.recording == .idle)
        #expect(rig.announcer.heard == [.recordingStarted, .recordingDiscarded])
        let page = try await rig.environment.notes.stream(after: nil, limit: 10)
        #expect(page.notes.isEmpty)
    }

    /// Its sibling, on the same clock: a tap stopped more than a second after the first is kept.
    @Test func aTapStoppedAfterASecondIsKept() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let clock = FakeClock()
        let model = rig.capture(pressClock: clock)
        await model.refresh()
        model.toggleRecording()
        await settled(model)
        guard case .recording(let id) = model.recording else {
            Issue.record("No recording started: \(String(describing: model.problem))")
            return
        }
        clock.advance(by: 1.5)
        model.toggleRecording()
        await settled(model)
        #expect(model.recording == .idle)
        #expect(rig.announcer.heard == [.recordingStarted, .recordingStopped])
        #expect(try await rig.environment.notes.capture(id)?.outcome == .stored)
    }

    @Test func aPressWhileStartingIsIgnored() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture()
        model.press(.holdStart)
        #expect(model.recording == .starting)
        model.toggleRecording()
        model.toggleRecording()
        #expect(model.recording == .starting)
        await settled(model)
        guard case .recording = model.recording else {
            Issue.record("No recording started")
            return
        }
        model.press(.holdRelease)
        await settled(model)
        #expect(rig.announcer.heard == [.recordingStarted, .recordingStopped])
    }

    @Test func startingARecordingEndsTheTypedCaptureInTheSameNote() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture(surface: .macPanel)
        await model.refresh()
        model.fieldChanged("a typed line")
        await settled(model)
        let note = try #require(model.noteID)

        model.press(.holdStart)
        await settled(model)
        #expect(model.typedCapture == nil)
        #expect(model.fieldText.isEmpty)
        model.press(.holdRelease)
        await settled(model)

        let stored = try #require(try await rig.environment.notes.note(note))
        #expect(stored.liveSegments.map(\.kind) == [.typed, .voice])
        #expect(stored.liveSegments.first?.text == "a typed line")
    }

    @Test func aRecordingThatCannotStartSaysWhy() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let recorder = try #require(rig.environment.recorder as? ScriptedRecorder)
        recorder.failNextStarts(with: KnotError.microphonePermissionRefused)
        let model = rig.capture()
        model.toggleRecording()
        await settled(model)
        #expect(model.recording == .idle)
        #expect(model.problem == .couldNotStartRecording(KnotError.microphonePermissionRefused.code))
        #expect(rig.announcer.heard == [.recordingCouldNotStart])
        #expect(model.fieldAcceptsTyping)
    }

    @Test func aSurfaceWithNoEngineSaysTheRecordingCouldNotStart() async throws {
        // The Watch composes no engine; its own app records. A KnotUI surface there says so.
        let rig = StoreRig()
        let model = rig.capture()
        model.toggleRecording()
        await settled(model)
        #expect(model.recording == .idle)
        #expect(model.problem == .couldNotStartRecording(KnotError.portUnavailable.code))
    }

    @Test func anObservedRecordingShowsItsNoteWhenPlacementArrivesOnALaterOpenState() async throws {
        // The recorder can publish durable frames before the store answers with the note ID.
        let rig = StoreRig()
        let earlier = try await rig.typed("about the roof", at: rig.clock.now()).noteID
        let id: CaptureID = rig.ids.make()
        let liveSince = rig.clock.now()
        let engine = RecordingStateEngine()
        engine.publish([
            voiceState(id, noteID: nil, liveSince: liveSince),
            voiceState(id, noteID: earlier, path: .inbox(KnotError.storeBusy.code), liveSince: liveSince),
        ])
        rig.environment.engine = engine
        let model = NoteViewModel(
            environment: rig.environment, context: rig.context(), followsAppendWindow: false, announcer: rig.announcer)
        model.prepareNewCapture()
        await settled(model)

        await model.observeRecordings()
        #expect(model.recording == .recording(id))
        #expect(model.noteID == earlier)
        #expect(model.capturePath == .inbox(KnotError.storeBusy.code))
    }

    @Test func aStoreRefreshDoesNotSupersedeLateRecordingPlacement() async throws {
        let rig = StoreRig()
        let second = try await rig.recording(at: rig.clock.now(), placement: .newNote)
        rig.clock.advance(by: 43)
        let first = try await rig.typed("shown before recording", at: rig.clock.now(), placement: .newNote)
        let id: CaptureID = rig.ids.make()
        let liveSince = rig.clock.now()
        let engine = RecordingStateEngine()
        engine.publish([
            voiceState(id, noteID: nil, liveSince: liveSince),
            voiceState(id, noteID: second.noteID, liveSince: liveSince),
        ])
        rig.environment.engine = engine
        let model = rig.capture()
        await model.refresh()
        try #require(model.noteID == first.noteID)

        let waiting = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        await rig.notes.afterNextAssetRead {
            waiting.continuation.finish()
            for await _ in release.stream { break }
        }

        let observing = Task { await model.observeRecordings() }
        var reads = waiting.stream.makeAsyncIterator()
        _ = await reads.next()
        #expect(model.noteID == first.noteID)

        // A store refresh during the suspended read of `second` must preserve the pending placement.
        await model.refresh()
        release.continuation.finish()
        await observing.value
        #expect(model.noteID == second.noteID)
    }

    @Test func textThatCannotBeSavedStaysInTheField() async throws {
        // No engine: the text cannot be saved anywhere, so it stays, and the surface says so.
        let rig = StoreRig()
        let model = rig.capture()
        model.fieldChanged("keep me")
        model.endCapture()
        await settled(model)
        #expect(model.fieldText == "keep me")
        #expect(model.problem == .couldNotSave(KnotError.portUnavailable.code))
    }
}

@MainActor
private func recordingModel(_ rig: StoreRig, engine: RecordingStateEngine, timer: ManualRecordingClock)
    -> NoteViewModel
{
    rig.environment.engine = engine
    return NoteViewModel(
        environment: rig.environment, context: rig.context(), announcer: rig.announcer, recordingClock: timer.clock)
}

@MainActor
private func waitForRecordingUpdate(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + SuiteWait.limit
    while !condition(), ContinuousClock.now < deadline { await Task.yield() }
}

private func voiceState(
    _ id: CaptureID, noteID: NoteID? = nil, outcome: CaptureOutcome = .open, path: CapturePath = .store,
    ending: RecordingEndReason? = nil, liveSince: Date? = nil
) -> CaptureState {
    CaptureState(
        captureID: id, kind: .voice, noteID: noteID, outcome: outcome, path: path, durableRevision: 1,
        recordingEnding: ending, liveSince: liveSince)
}

/// Supplies finite batches of states so a test can await their consumption without polling.
private final class RecordingStateEngine: CaptureEngine {
    private let nextStates = Mutex<[CaptureState]>([])
    private let presses: Mutex<[Result<RecordingPressOutcome, KnotError>]>

    init(presses: [RecordingPressOutcome] = [], firstPressError: KnotError? = nil) {
        var results = presses.map { Result<RecordingPressOutcome, KnotError>.success($0) }
        if let firstPressError { results.insert(.failure(firstPressError), at: 0) }
        self.presses = Mutex(results)
    }

    func publish(_ states: [CaptureState]) { nextStates.withLock { $0 = states } }

    func states() -> AsyncStream<CaptureState> {
        let batch = nextStates.withLock { states in
            defer { states.removeAll() }
            return states
        }
        return AsyncStream { continuation in
            for state in batch { continuation.yield(state) }
            continuation.finish()
        }
    }

    func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState { throw .portUnavailable }
    func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState {
        throw .portUnavailable
    }
    func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw .portUnavailable }
    func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw .portUnavailable }

    func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
        -> RecordingPressOutcome
    {
        let result = presses.withLock { $0.isEmpty ? .success(.ignored) : $0.removeFirst() }
        return try result.get()
    }
}

private actor FailedStopEngine: CaptureEngine {
    let id: CaptureID
    let liveSince: Date
    let throwsOnStop: Bool
    private var started = false

    init(id: CaptureID, liveSince: Date, throwsOnStop: Bool) {
        self.id = id
        self.liveSince = liveSince
        self.throwsOnStop = throwsOnStop
    }

    nonisolated func states() -> AsyncStream<CaptureState> { AsyncStream { $0.finish() } }
    func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState { throw .portUnavailable }
    func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState {
        throw .portUnavailable
    }
    func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw .portUnavailable }
    func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw .portUnavailable }

    func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
        -> RecordingPressOutcome
    {
        if !started {
            guard action != .stop else { return .ignored }
            started = true
            return .started(voiceState(id, liveSince: liveSince))
        }
        guard action != .start else { return .ignored }
        if throwsOnStop { throw .writeFailed }
        return .stopped(voiceState(id, outcome: .failed(KnotError.writeFailed.code)))
    }
}
