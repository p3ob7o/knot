import Foundation
import KnotFakes
import KnotStore
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotApp
@testable import KnotCapture
@testable import KnotCore

/// What the composition does when the app comes forward (WP-22, row 22b): it ingests `Inbox/`
/// once recovery has ended, wakes the queue within the launch's release, and tells the speech
/// module, which never holds the other two. Every check waits on the composition's own word
/// that it has handled the event (`Seams.cameForwardHandled`), or on what the event must bring.
@Suite("The app coming forward")
struct LifecycleEventTests {
    /// The test seams with a fake lifecycle, and a count of the events the composition handled.
    static func seams(_ lifecycle: FakeLifecycle, handled: EventCount) -> LiveComposition.Seams {
        var seams = LiveComposition.Seams.forTests
        seams.lifecycle = lifecycle
        seams.cameForwardHandled = { handled.add() }
        return seams
    }

    @Test("An event while recovery runs ingests no earlier launch's item ahead of recovery")
    func eventDuringRecoveryIngestsNothingEarly() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        try await WiringTests.earlierStore(folder) { _ in }
        // An earlier launch's item in Inbox/: a composition whose store never opens writes it.
        let other = folder.compose()
        let state = try await typeLine("a synthetic line of an earlier launch", in: other)
        _ = try await other.environment.engine.end(state.captureID)
        #expect(inboxManifests(folder.locations).count == 1)

        let lifecycle = FakeLifecycle()
        let handled = EventCount()
        let recorder = HoldingRecorder()
        var seams = Self.seams(lifecycle, handled: handled)
        seams.recorder = recorder
        let composition = folder.compose(seams: seams)
        let running = Task { await composition.runLaunchSequence() }
        // Recovery is in its first step, recovering the recordings.
        await SuiteWait.until("recovery to reach the recorder") { recorder.entered }
        lifecycle.send(.cameForward)
        await SuiteWait.until("the event to be handled") { handled.value == 1 }
        #expect(inboxManifests(folder.locations).count == 1, "The event ingested ahead of recovery.")

        recorder.release()
        let report = try #require(await SuiteWait.value("the launch") { await running.value })
        #expect(report.outcome(of: .recovery) == .done)
        // Recovery's own ingest took the item, once.
        #expect(try await streamTexts(composition) == ["a synthetic line of an earlier launch."])
        #expect(inboxManifests(folder.locations).isEmpty)
    }

    /// An item that lands after recovery's own ingest has looked, with an event before recovery
    /// ends: the event ingests nothing, and the launch answers it when recovery ends, so the
    /// item is stored with no second event.
    @Test("An event that came while recovery ran is answered when recovery ends")
    func eventDuringRecoveryIsAnsweredAtItsEnd() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        try await WiringTests.earlierStore(folder) { _ in }
        let lifecycle = FakeLifecycle()
        let handled = EventCount()
        let recorder = HoldingRecorder(holdsIn: .finishingRecordings)
        var seams = Self.seams(lifecycle, handled: handled)
        seams.recorder = recorder
        let composition = folder.compose(seams: seams)
        let running = Task { await composition.runLaunchSequence() }
        // Recovery is in its last step, finishing the recordings: its ingest has looked.
        await SuiteWait.until("recovery to finish its recordings") { recorder.entered }
        let other = folder.compose()
        let state = try await typeLine("a synthetic line after recovery's ingest", in: other)
        _ = try await other.environment.engine.end(state.captureID)
        #expect(inboxManifests(folder.locations).count == 1)
        lifecycle.send(.cameForward)
        await SuiteWait.until("the event to be handled") { handled.value == 1 }
        #expect(inboxManifests(folder.locations).count == 1, "The event ingested ahead of recovery.")

        recorder.release()
        let report = try #require(await SuiteWait.value("the launch") { await running.value })
        #expect(report.outcome(of: .recovery) == .done)
        await SuiteWait.until("the item to be ingested at recovery's end") {
            inboxManifests(folder.locations).isEmpty
        }
        #expect(try await streamTexts(composition) == ["a synthetic line after recovery's ingest."])
        #expect(handled.value == 1)
    }

    @Test("An event before the launch releases the queue wakes nothing in it")
    func eventBeforeReleaseWakesNothing() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transcriber = ScriptedTranscriber()
        transcriber.scriptUnscriptedFiles(pieces: ScriptedTranscriber.defaultScript)
        let cleaner = WatchedCleaner()
        let lifecycle = FakeLifecycle()
        let handled = EventCount()
        let recorder = HoldingRecorder()
        var seams = Self.seams(lifecycle, handled: handled)
        seams.transcriber = transcriber
        seams.cleaner = cleaner
        seams.recorder = recorder
        let composition = folder.compose(seams: seams)
        var mine: CaptureID?
        try await WiringTests.earlierStore(folder, deviceID: composition.deviceID) { store in
            mine = try await WiringTests.storedRecording(in: store, ids: SystemIDGenerator())
        }
        let segment = SegmentID(try #require(mine))
        let running = Task { await composition.runLaunchSequence() }
        await SuiteWait.until("recovery to reach the recorder") { recorder.entered }
        lifecycle.send(.cameForward)
        await SuiteWait.until("the event to be handled") { handled.value == 1 }
        // The processing queue watches the cleaner from the first time it is woken: no watch, no
        // wake, so no drain began, and the job waits.
        #expect(cleaner.watches == 0, "The event woke the queue before the launch released it.")
        #expect(transcriber.runCount == 0)

        recorder.release()
        _ = try #require(await SuiteWait.value("the launch") { await running.value })
        let done = await job(
            JobID.transcribe(of: segment), of: segment, in: composition, "the job to run after the release"
        ) { $0.state == .done }
        #expect(done != nil)
    }

    @Test("The event tells the speech module")
    func eventTellsTheSpeechModule() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let lifecycle = FakeLifecycle()
        let told = EventCount()
        var seams = Self.seams(lifecycle, handled: EventCount())
        seams.speechCameForward = { _ in told.add() }
        let composition = folder.compose(seams: seams)
        _ = try #require(await launch(composition))
        #expect(told.value == 0)
        lifecycle.send(.cameForward)
        await SuiteWait.until("the speech module to be told") { told.value == 1 }
    }

    /// A job that could not run, its model not installed, runs once the model is here and the
    /// app comes forward: the event wakes the queue. With `speechHeld`, the speech module's call
    /// never returns, and the event still ingests and wakes.
    @Test("The event wakes the queue, and ingests, while the speech module's call waits", arguments: [false, true])
    func eventWakesTheQueue(speechHeld: Bool) async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transcriber = ScriptedTranscriber(readiness: .notInstalled)
        transcriber.scriptUnscriptedFiles(pieces: ScriptedTranscriber.defaultScript)
        let lifecycle = FakeLifecycle()
        var seams = Self.seams(lifecycle, handled: EventCount())
        seams.transcriber = transcriber
        let speech = HeldCall()
        if speechHeld { seams.speechCameForward = { _ in await speech.wait() } }
        let composition = folder.compose(seams: seams)
        var mine: CaptureID?
        try await WiringTests.earlierStore(folder, deviceID: composition.deviceID) { store in
            mine = try await WiringTests.storedRecording(in: store, ids: SystemIDGenerator())
        }
        let segment = SegmentID(try #require(mine))
        let transcribe = JobID.transcribe(of: segment)
        _ = try #require(await launch(composition))
        let deferred = await job(transcribe, of: segment, in: composition, "the job to defer") {
            $0.state == .queued && transcriber.runCount > 0
        }
        #expect(deferred != nil)
        // Another process's item lands in Inbox/, and the model arrives, with no wake of its own.
        let other = folder.compose()
        let state = try await typeLine("a synthetic line from another process", in: other)
        _ = try await other.environment.engine.end(state.captureID)
        transcriber.setReadiness(.ready)

        lifecycle.send(.cameForward)
        let done = await job(transcribe, of: segment, in: composition, "the job to run after the event") {
            $0.state == .done
        }
        #expect(done != nil)
        await SuiteWait.until("the item to be ingested") { inboxManifests(folder.locations).isEmpty }
        #expect(try await streamTexts(composition).contains("a synthetic line from another process."))
        if speechHeld { #expect(speech.waiting == 1) }
    }

    @Test func movingToBackgroundRequestsGraceForForegroundWork() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let lifecycle = FakeLifecycle()
        let transcriber = PausedTranscriber()
        defer { transcriber.release.finish() }
        let grants = EventCount()
        var seams = Self.seams(lifecycle, handled: EventCount())
        seams.transcriber = transcriber
        seams.processingBackgroundRunner = ObservedBackgroundRunner(started: grants)
        let composition = folder.compose(seams: seams)
        try await WiringTests.earlierStore(folder, deviceID: composition.deviceID) { store in
            _ = try await WiringTests.storedRecording(in: store, ids: SystemIDGenerator())
        }
        _ = try #require(await launch(composition))
        await SuiteWait.until("foreground work starts") { transcriber.starts.value == 1 }
        lifecycle.send(.wentToBackground)
        await SuiteWait.until("the composition requests a background grant") { grants.value == 1 }
    }

    @Test func aForegroundStopBlockedInSaveGetsBackgroundProcessingTime() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let lifecycle = FakeLifecycle()
        let transcriber = ScriptedTranscriber()
        transcriber.scriptUnscriptedFiles(pieces: ScriptedTranscriber.defaultScript)
        let held = HookHold()
        let grants = EventCount()
        var seams = Self.seams(lifecycle, handled: EventCount())
        seams.transcriber = transcriber
        seams.recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock())
        seams.processingBackgroundRunner = ObservedBackgroundRunner(started: grants)
        seams.storeHooks = StoreHooks(reached: { point in
            if point == .insideSave { held.hold() }
        })
        let composition = folder.compose(seams: seams)
        _ = try #require(await launch(composition))
        let engine = composition.environment.engine
        let states = engine.states()
        let recording = try await engine.begin(CaptureRequest(kind: .voice, surface: .app))
        try #require(await recordingHasFrames(recording.captureID, states: states))

        let stop = Task { try await engine.end(recording.captureID) }
        defer { held.release() }
        try #require(await SuiteWait.until("the stop to reach the held store save") { held.isReached })
        let segment = SegmentID(recording.captureID)
        #expect(try await composition.environment.notes.jobs(for: segment).isEmpty)
        lifecycle.send(.wentToBackground)
        try #require(await SuiteWait.until("background time starts before the save finishes") { grants.value == 1 })
        #expect(transcriber.runCount == 0)
        held.release()

        #expect(try await stop.value.outcome == .stored)
        let finished = await job(
            JobID.transcribe(of: segment), of: segment, in: composition, "processing under the background grant"
        ) { $0.state == .done }
        #expect(finished != nil)
        #expect(grants.value == 1)
    }

    @Test func foregroundStopKeepsItsBackgroundHandoffThroughInboxIngest() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let lifecycle = FakeLifecycle()
        let transcriber = ScriptedTranscriber()
        transcriber.scriptUnscriptedFiles(pieces: ScriptedTranscriber.defaultScript)
        let held = HookHold()
        defer { held.release() }
        let grants = EventCount()
        var seams = Self.seams(lifecycle, handled: EventCount())
        seams.transcriber = transcriber
        seams.recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock())
        seams.processingBackgroundRunner = ObservedBackgroundRunner(started: grants)
        seams.storeHooks = StoreHooks(statements: { sql in
            if sql.hasPrefix("INSERT INTO job ("), !held.isReached { held.hold() }
        })
        let composition = folder.compose(seams: seams)
        let engine = composition.environment.engine
        let states = engine.states()

        // Start before store open so this recording takes the Inbox path even after launch.
        let recording = try await engine.begin(CaptureRequest(kind: .voice, surface: .app))
        #expect(recording.path == .inbox(KnotError.storeNotOpen.code))
        try #require(await recordingHasFrames(recording.captureID, states: states))
        _ = try #require(await launch(composition))
        let stopped = try await engine.end(recording.captureID)
        #expect(stopped.outcome == .stored)
        #expect(stopped.path == recording.path)
        try #require(await SuiteWait.until("Inbox ingest to reach job creation") { held.isReached })
        let segment = SegmentID(recording.captureID)
        #expect(try await composition.environment.notes.jobs(for: segment).isEmpty)

        lifecycle.send(.wentToBackground)
        try #require(await SuiteWait.until("background time starts while Inbox ingest is held") { grants.value == 1 })
        #expect(transcriber.runCount == 0)
        held.release()

        let finished = await job(
            JobID.transcribe(of: segment), of: segment, in: composition, "processing after Inbox ingest"
        ) { $0.state == .done }
        #expect(finished != nil)
    }

    @Test func aForegroundStopReleasesBackgroundTimeWhenRecorderStartFails() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let lifecycle = FakeLifecycle()
        let recorder = HeldFailingStartRecorder()
        defer { recorder.release() }
        let grants = EventCount()
        let finished = EventCount()
        let foregroundEvents = EventCount()
        var seams = Self.seams(lifecycle, handled: foregroundEvents)
        seams.recorder = recorder
        seams.processingBackgroundRunner = ObservedBackgroundRunner(started: grants, finished: finished)
        let composition = folder.compose(seams: seams)
        _ = try #require(await launch(composition))
        let engine = composition.environment.engine
        let saves = try #require(composition.foregroundSaves)

        let start = Task { try await engine.begin(CaptureRequest(kind: .voice, surface: .app)) }
        try #require(await SuiteWait.until("the recorder to wait for input") { recorder.captureID != nil })
        let capture = try #require(recorder.captureID)
        let segment = SegmentID(capture)
        let stop = Task { try await engine.end(capture) }
        try #require(await SuiteWait.until("the foreground stop to register its save") { saves.contains(segment) })

        lifecycle.send(.wentToBackground)
        try #require(await SuiteWait.until("background time starts while the stop is waiting") { grants.value == 1 })
        #expect(finished.value == 0)
        recorder.release()

        let error = await #expect(throws: KnotError.self) { try await start.value }
        #expect(error?.code == KnotError.noInputDevice.code)
        _ = try await stop.value
        #expect(!saves.contains(segment))
        await SuiteWait.until("the background grant to finish", limit: .seconds(10)) { finished.value == 1 }
        lifecycle.send(.cameForward)
        await SuiteWait.until("the next lifecycle event to be handled", limit: .seconds(10)) {
            foregroundEvents.value == 1
        }
    }

    @Test func aColdBackgroundLaunchLeavesProcessingToTheExplicitDrain() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let lifecycle = FakeLifecycle(inForeground: false)
        let transcriber = ScriptedTranscriber()
        transcriber.scriptUnscriptedFiles(pieces: ScriptedTranscriber.defaultScript)
        let grants = EventCount()
        var seams = Self.seams(lifecycle, handled: EventCount())
        seams.transcriber = transcriber
        seams.processingBackgroundRunner = ObservedBackgroundRunner(started: grants)
        let composition = folder.compose(seams: seams)
        var capture: CaptureID?
        try await WiringTests.earlierStore(folder, deviceID: composition.deviceID) { store in
            capture = try await WiringTests.storedRecording(in: store, ids: SystemIDGenerator())
        }
        let segment = SegmentID(try #require(capture))
        _ = try #require(await launch(composition))
        let queue = composition.environment.queue
        try await queue.enqueue(segment)
        #expect(transcriber.runCount == 0)
        #expect(try await composition.environment.notes.jobs(for: segment).first?.state == .queued)
        let runner = ScriptedBackgroundRunner(name: "intent")
        #expect(await queue.drain(using: runner) { _ in } == .idle)
        #expect(runner.reports.contains { $0.step == .transcribe })
        #expect(grants.value == 0)
    }

    @Test("A dropped composition is not kept alive by its lifecycle watches")
    func droppedCompositionGoes() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let lifecycle = FakeLifecycle()
        let box = WeakComposition()
        do {
            let composition = folder.compose(seams: Self.seams(lifecycle, handled: EventCount()))
            box.set(composition)
            _ = try #require(await launch(composition))
        }
        await SuiteWait.until("the dropped composition to go") { !box.alive }
        lifecycle.send(.cameForward)
    }
}

/// A count that several tasks add to.
final class EventCount: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}

/// A call that never returns, kept for the length of the test process, as a call that waits for
/// a download does.
final class HeldCall: Sendable {
    private static let parked = Mutex<[CheckedContinuation<Void, Never>]>([])
    private let count = Mutex(0)
    var waiting: Int { count.withLock { $0 } }

    func wait() async {
        count.withLock { $0 += 1 }
        await withCheckedContinuation { (parked: CheckedContinuation<Void, Never>) in
            Self.parked.withLock { $0.append(parked) }
        }
    }
}

/// The scripted cleaner, with a count of the watches of its availability: the processing queue
/// opens one the first time it is woken.
final class WatchedCleaner: Cleaner {
    private let inner = ScriptedCleaner()
    private let count = Mutex(0)
    var watches: Int { count.withLock { $0 } }

    func availability() async -> CleanupAvailability { await inner.availability() }

    func availabilityChanges() -> AsyncStream<CleanupAvailability> {
        count.withLock { $0 += 1 }
        return inner.availabilityChanges()
    }

    func clean(_ rawTranscript: String, proposeTitle: Bool) async throws(KnotError) -> CleanupResult {
        try await inner.clean(rawTranscript, proposeTitle: proposeTitle)
    }
}

/// A recorder that holds the launch inside recovery until `release()`, and records nothing and
/// opens no input. It holds either in recovery's first step, recovering the recordings (from
/// the review of pull request 103), or in its last, finishing them: it then reports one orphaned
/// recording with no audio and no row, whose working file recovery removes after its ingest.
final class HoldingRecorder: Recorder {
    enum Hold: Sendable {
        case recoveringRecordings, finishingRecordings
    }

    private let hold: Hold
    private let orphan = CaptureID(uuid: UUID())
    private let state = Mutex<(entered: Bool, released: Bool, waiter: CheckedContinuation<Void, Never>?)>(
        (false, false, nil))

    init(holdsIn hold: Hold = .recoveringRecordings) {
        self.hold = hold
    }

    var entered: Bool { state.withLock { $0.entered } }

    func release() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    private func waitForRelease() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = state.withLock { state -> Bool in
                state.entered = true
                if state.released { return true }
                state.waiter = continuation
                return false
            }
            if now { continuation.resume() }
        }
    }

    func prepare() async {}

    func start(_ request: RecordingRequest) async throws(KnotError) -> any RecordingSession {
        throw KnotError.portUnavailable
    }

    func recoverOrphans(currentLaunch: LaunchID) async throws(KnotError) -> [RecordedAudio] {
        switch hold {
        case .recoveringRecordings:
            await waitForRelease()
            return []
        case .finishingRecordings:
            return [RecordedAudio(captureID: orphan, frames: 0, sampleRate: 16_000, ending: .stopped, workingFile: nil)]
        }
    }

    func convert(_ recording: RecordedAudio) async throws(KnotError) -> ConvertedRecording {
        throw KnotError.portUnavailable
    }

    func removeWorkingFile(of capture: CaptureID) async throws(KnotError) {
        if hold == .finishingRecordings, capture == orphan { await waitForRelease() }
    }
}

/// A composition held weakly.
final class WeakComposition: Sendable {
    private struct Reference: Sendable { weak var value: LiveComposition? }
    private let held = Mutex(Reference())
    func set(_ composition: LiveComposition) { held.withLock { $0.value = composition } }
    var alive: Bool { held.withLock { $0.value != nil } }
}

private struct ObservedBackgroundRunner: BackgroundRunner {
    let name = "test_grace"
    let started: EventCount
    var finished: EventCount? = nil

    func run(_ work: BackgroundWork) async throws(KnotError) {
        started.add()
        defer { finished?.add() }
        try await work.body { _ in }
    }
}

private final class HeldFailingStartRecorder: Recorder {
    private let held = AsyncStream<Void>.makeStream()
    private let startedCapture = Mutex<CaptureID?>(nil)
    var captureID: CaptureID? { startedCapture.withLock { $0 } }

    func release() { held.continuation.finish() }

    func prepare() async {}

    func start(_ request: RecordingRequest) async throws(KnotError) -> any RecordingSession {
        startedCapture.withLock { $0 = request.captureID }
        var iterator = held.stream.makeAsyncIterator()
        _ = await iterator.next()
        throw KnotError.noInputDevice
    }

    func recoverOrphans(currentLaunch: LaunchID) async throws(KnotError) -> [RecordedAudio] { [] }

    func convert(_ recording: RecordedAudio) async throws(KnotError) -> ConvertedRecording {
        throw KnotError.portUnavailable
    }

    func removeWorkingFile(of capture: CaptureID) async throws(KnotError) {}
}

private struct PausedTranscriber: Transcriber {
    private let gate = AsyncStream<Void>.makeStream()
    let starts = EventCount()
    var release: AsyncStream<Void>.Continuation { gate.continuation }
    var locale: Locale { Locale(identifier: "en-US") }

    func readiness() async -> TranscriberReadiness { .ready }

    func install(progress: @escaping @Sendable (Double) -> Void) async throws(KnotError) {}

    func transcribe(file: URL, from offset: Duration, budget: Duration?) async throws(KnotError) -> TranscriptionRun {
        starts.add()
        var iterator = gate.stream.makeAsyncIterator()
        _ = await iterator.next()
        throw KnotError.cancelled
    }

    func live(_ chunks: AsyncStream<AudioChunk>) -> AsyncStream<LiveTranscriptEvent> { AsyncStream { $0.finish() } }
}
