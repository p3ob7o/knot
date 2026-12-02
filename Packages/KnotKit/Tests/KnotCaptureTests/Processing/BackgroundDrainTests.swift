import KnotCapture
import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@Suite struct BackgroundDrainTests {
    @Test @MainActor func aBackgroundWakeLeavesTheJobToItsExplicitDrain() async throws {
        let rig = Rig()
        let segment = try await storedRecording(rig)
        let lifecycle = FakeLifecycle(inForeground: false)
        let automatic = BackgroundTaskBackend()
        let queue = StandardProcessingQueue(
            notes: rig.notes, assets: rig.assets, transcriber: rig.transcriber, cleaner: rig.cleaner,
            clock: rig.clock, ids: rig.ids, autoDrain: automatic.runner,
            autoDrainWhen: { lifecycle.isInForeground })
        try await queue.enqueue(segment)
        await queue.wake()
        #expect(automatic.begins == 0)
        #expect(try await job(.transcribe, in: rig, segment: segment).state == .queued)

        let explicit = BackgroundTaskBackend()
        #expect(await queue.drain(using: explicit.runner) { _ in } == .idle)
        #expect(automatic.begins == 0)
        #expect(explicit.begins == 1)
        #expect(try await job(.transcribe, in: rig, segment: segment).state == .done)
    }

    @Test @MainActor func aBackgroundGrantFinishesTheForegroundSegmentAndLeavesNewJobsQueued() async throws {
        let rig = Rig()
        let first = try await storedRecording(rig)
        let lifecycle = FakeLifecycle()
        let transcriber = HeldTranscriber(rig.transcriber, heldRunsDie: false)
        transcriber.holds.hold(1)
        defer { transcriber.holds.releaseAll() }
        let queue = StandardProcessingQueue(
            notes: rig.notes, assets: rig.assets, transcriber: transcriber, cleaner: rig.cleaner,
            clock: rig.clock, ids: rig.ids, autoDrain: StraightThroughRunner(),
            autoDrainWhen: { lifecycle.isInForeground })
        await queue.wake()
        try #require(await transcriber.holds.untilHeld(1))

        lifecycle.send(.wentToBackground)
        let grant = BackgroundTaskBackend()
        let began = AsyncStream<Bool>.makeStream()
        grant.didBegin = { began.continuation.yield(true) }
        let grace = Task { await queue.finishForegroundWork(using: grant.runner) }
        let didBegin = await SuiteWait.value("the UIKit grant starts") {
            var events = began.stream.makeAsyncIterator()
            return await events.next() == true
        }
        try #require(didBegin == true)
        let second = try await storedRecording(rig)
        try await queue.enqueue(second)
        transcriber.holds.releaseAll()
        await grace.value

        #expect(grant.ends == 1)
        #expect(try await job(.clean, in: rig, segment: first).state == .done)
        #expect(try await job(.transcribe, in: rig, segment: second).state == .queued)
        #expect(await queue.drain(using: grant.runner) { _ in } == .idle)
        #expect(try await job(.transcribe, in: rig, segment: second).state == .done)
    }

    @Test func backgroundDrainsSkipRecognitionUntilTheForeground() async throws {
        let rig = Rig()
        let segment = try await RecogniseJobTests.storedDrawing(rig)
        let recogniser = ScriptedInkRecogniser()
        recogniser.script(InkDrawingData(bytes: RecogniseJobTests.drawing), text: "buy milk")
        let queue = RecogniseJobTests.queue(rig, recogniser)
        let waiting = try await RecogniseJobTests.job(rig, segment)

        let runner = await BackgroundTaskBackend().runner
        #expect(await queue.drain(using: runner) { _ in } == .idle)
        #expect(try await RecogniseJobTests.job(rig, segment) == waiting)
        #expect(waiting.state == .queued && waiting.attempts == 0)
        #expect(recogniser.recognitionCount == 0)

        #expect(await queue.drain(using: StraightThroughRunner(name: "mac")) { _ in } == .idle)
        #expect(try await RecogniseJobTests.job(rig, segment).state == .done)
        #expect(recogniser.recognitionCount == 1)
    }

    @Test func speechCheckpointsAndCleanupReportProgressInsideTheGrant() async throws {
        let rig = Rig(runBudget: .seconds(1))
        let segment = try await storedRecording(rig)
        let backend = BackgroundTaskBackend()
        let runner = await backend.runner
        let reports = Mutex<[BackgroundProgress]>([])
        #expect(
            await rig.queue.drain(using: runner) { progress in
                reports.withLock { $0.append(progress) }
            } == .idle)

        let seen = reports.withLock { $0 }
        let fractions = seen.map(\.fraction)
        #expect(fractions == fractions.sorted())
        #expect(fractions.allSatisfy { (0...1).contains($0) })
        #expect(Set(seen.filter { $0.step == .transcribe }.map(\.fraction)).count >= 4)
        #expect(Set(seen.filter { $0.step == .clean }.map(\.fraction)).count == 2)
        #expect(seen.dropLast().allSatisfy { $0.fraction < 1 })
        #expect(seen.last == BackgroundProgress(fraction: 1, step: nil))
        #expect(await backend.ends == 1)
        #expect(try await rig.notes.segment(segment)?.textOrigin == .cleaned)
    }

    @Test(arguments: [nil, KnotError.transcriptionFailed])
    func expirationDuringSpeechPreservesTheLastSavedRun(heldError: KnotError?) async throws {
        let rig = Rig()
        let segment = try await storedRecording(rig)
        let transcriber = HeldTranscriber(rig.transcriber, heldRunsDie: false, heldError: heldError)
        transcriber.holds.hold(2)
        defer { transcriber.holds.releaseAll() }
        let queue = StandardProcessingQueue(
            notes: rig.notes, assets: rig.assets, transcriber: transcriber, cleaner: rig.cleaner,
            clock: rig.clock, ids: rig.ids, runBudget: .seconds(1))
        let backend = BackgroundTaskBackend()
        let runner = await backend.runner
        let drain = Task { await queue.drain(using: runner) { _ in } }
        try #require(await transcriber.holds.untilHeld(2))
        await backend.expire()
        transcriber.holds.releaseAll()

        #expect(await SuiteWait.value("the expired drain") { await drain.value } == .yielded)
        let waiting = try await job(.transcribe, in: rig, segment: segment)
        #expect(waiting.state == .queued && waiting.attempts == 0 && waiting.deaths == 0)
        #expect(waiting.notBefore == nil)
        #expect(waiting.resumeAt == .seconds(1))
        #expect(try await rig.notes.segment(segment)?.rawTranscript == "a scripted")

        #expect(await queue.drain(using: runner) { _ in } == .idle)
        #expect(transcriber.offsets == [.zero, .seconds(1), .seconds(1), .seconds(2)])
        #expect(try await rig.notes.segment(segment)?.rawTranscript == "a scripted transcript of a recording")
        #expect(try await job(.clean, in: rig, segment: segment).state == .done)
    }

    @Test(arguments: [nil, KnotError.cleanupTimedOut])
    func expirationDuringCleanupLeavesTheRawTranscriptAndQueuedJob(heldError: KnotError?) async throws {
        let rig = Rig()
        let segment = try await storedRecording(rig)
        let cleaner = HeldCleaner(rig.cleaner, heldError: heldError)
        cleaner.holds.hold(1)
        defer { cleaner.holds.releaseAll() }
        let queue = StandardProcessingQueue(
            notes: rig.notes, assets: rig.assets, transcriber: rig.transcriber, cleaner: cleaner,
            clock: rig.clock, ids: rig.ids)
        let backend = BackgroundTaskBackend()
        let runner = await backend.runner
        let drain = Task { await queue.drain(using: runner) { _ in } }
        try #require(await cleaner.holds.untilHeld(1))
        await backend.expire()
        cleaner.holds.releaseAll()

        #expect(await SuiteWait.value("the expired drain") { await drain.value } == .yielded)
        let waiting = try await job(.clean, in: rig, segment: segment)
        #expect(waiting.state == .queued && waiting.attempts == 0 && waiting.deaths == 0)
        #expect(waiting.notBefore == nil)
        #expect(try await rig.notes.segment(segment)?.textOrigin == .rawTranscript)

        #expect(await queue.drain(using: runner) { _ in } == .idle)
        #expect(try await rig.notes.segment(segment)?.textOrigin == .cleaned)
        #expect(rig.transcriber.runCount == 1)
    }

    @Test func expirationAfterTheFinalCheckpointStillQueuesCleanup() async throws {
        let rig = Rig()
        let segment = try await storedRecording(rig)
        let runner = StraightThroughRunner()
        let queue = StandardProcessingQueue(
            notes: CancellationSensitiveStore(store: rig.notes), assets: rig.assets,
            transcriber: rig.transcriber, cleaner: rig.cleaner, clock: rig.clock, ids: rig.ids,
            log: KnotLog(.capture, sink: ExpireAtCheckpoint(runner: runner)))

        #expect(await queue.drain(using: runner) { _ in } == .yielded)
        #expect(try await job(.transcribe, in: rig, segment: segment).state == .done)
        #expect(try await job(.clean, in: rig, segment: segment).state == .queued)

        #expect(await queue.drain(using: runner) { _ in } == .idle)
        #expect(try await job(.clean, in: rig, segment: segment).state == .done)
        #expect(try await rig.notes.segment(segment)?.textOrigin == .cleaned)
        #expect(rig.transcriber.runCount == 1)
    }

    @Test(arguments: [JobKind.transcribe, .clean])
    func aStepThatReportsNoTimeYieldsTheDrain(step: JobKind) async throws {
        let rig = Rig()
        let segment = try await storedRecording(rig)
        switch step {
        case .transcribe: rig.transcriber.failNextRuns(with: .noBackgroundTime)
        case .clean: rig.cleaner.script(.failure(.noBackgroundTime))
        case .recognise: Issue.record("Expected a voice-processing step.")
        }

        let runner = await BackgroundTaskBackend().runner
        #expect(await rig.queue.drain(using: runner) { _ in } == .yielded)
        let queued = try await job(step, in: rig, segment: segment)
        #expect(queued.state == .queued && queued.attempts == 0)
        #expect(queued.lastErrorCode == KnotError.noBackgroundTime.code)

        #expect(await rig.queue.drain(using: runner) { _ in } == .idle)
        #expect(try await job(step, in: rig, segment: segment).state == .done)
    }

    private func storedRecording(_ rig: Rig) async throws -> SegmentID {
        rig.transcriber.scriptUnscriptedFiles(pieces: ScriptedTranscriber.defaultScript)
        let begun = try await rig.beginRecording()
        _ = try await rig.engine.end(begun.captureID)
        return SegmentID(begun.captureID)
    }

    private func job(_ kind: JobKind, in rig: Rig, segment: SegmentID) async throws -> Job {
        try #require(try await rig.notes.jobs(for: segment).first { $0.kind == kind })
    }
}

// The test recording transcribes in one run. This event fires synchronously after the
// fixture store commits that checkpoint and before the queue reads the job back.
private struct ExpireAtCheckpoint: LogSink {
    let runner: StraightThroughRunner

    func write(_ record: LogRecord) {
        if record.event == "transcript_run_saved" { runner.endTime() }
    }
}
