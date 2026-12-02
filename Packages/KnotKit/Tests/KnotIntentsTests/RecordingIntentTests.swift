import AppIntents
import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotIntents

@Suite struct RecordingIntentTests {
    @Test("repeating-start-or-stop-recording-changes-nothing", .tags(.named))
    func repeatingStartAndStop() async throws {
        let rig = RecordingIntentRig(exposeRecordingState: false)
        defer { rig.preview.remove() }

        try await rig.stop()
        #expect(await rig.engine.actions == [.stop])
        try await rig.start()
        let id = try #require(rig.state.read().captureID)
        try await rig.start()
        #expect(rig.state.read().captureID == id)
        #expect(await rig.engine.actions == [.stop, .start, .start])
        #if os(macOS)
            #expect(rig.router.destinations == [.capture, .capture])
        #endif

        await rig.waitForDurableAudio()
        rig.clock.advance(by: 2)
        try await rig.stop()
        #expect(rig.state.read().phase == .idle)
        try await rig.stop()
        #expect(await rig.engine.actions == [.stop, .start, .start, .stop, .stop])
        #if os(iOS)
            #expect(rig.queue.drains.withLock { $0 } == ["test grant"])
        #endif
    }

    @Test func openIntentsRouteToTheirDestination() async throws {
        let rig = RecordingIntentRig()
        defer { rig.preview.remove() }
        try await performWithoutDonation(OpenCaptureIntent(manager: rig.preview.manager))
        try await performWithoutDonation(OpenSearchIntent(manager: rig.preview.manager))
        #expect(rig.router.destinations == [.capture, .search])
        #expect(await rig.engine.requests.isEmpty)
    }

    #if os(iOS)
        @Test(arguments: [true, false])
        func toggleUsesEnginePhaseEvenWithAStaleValue(_ shown: Bool) async throws {
            let rig = RecordingIntentRig()
            defer { rig.preview.remove() }
            rig.state.write(
                RecordingStateSnapshot(phase: .recording, captureID: CaptureID(uuid: UUID()), ownerPID: -1))
            try await rig.toggle(value: shown)
            #expect(rig.state.read().phase == .recording)
            await rig.waitForDurableAudio()
            rig.clock.advance(by: 2)
            try await rig.toggle(value: shown)
            #expect(rig.state.read().phase == .idle)
            #expect(await rig.engine.actions == [.toggle, .toggle])
            #expect(await rig.engine.requests.map(\.placement) == [.window, .window])
            #expect(rig.queue.drains.withLock { $0 } == ["test grant"])
        }

        @Test(arguments: [true, false])
        func activitiesOffWaitForActivationAfterConfirmation(_ becomesActive: Bool) async throws {
            let rig = RecordingIntentRig(activitiesEnabled: false)
            defer { rig.preview.remove() }
            let confirmations = Mutex(0)
            let checks = Mutex(0)
            let active = Mutex(false)
            let lifecycle = rig.lifecycle
            let engine = rig.engine
            let toggle = ToggleRecordingIntent(
                manager: rig.preview.manager,
                services: RecordingIntentServices(
                    hasMicrophonePermission: { true },
                    confirmForeground: {
                        confirmations.withLock { $0 += 1 }
                        // A lifecycle foreground signal alone does not mean UIKit is active.
                        lifecycle.send(.cameForward)
                    }, isApplicationActive: { active.withLock { $0 } }, runner: rig.runner,
                    waitForActivationCheck: {
                        #expect(await engine.actions == [.stop])
                        let check = checks.withLock {
                            $0 += 1
                            return $0
                        }
                        if check == 2 && becomesActive { active.withLock { $0 = true } }
                    }))
            toggle.value = false
            if becomesActive {
                try await performWithoutDonation(toggle)
                #expect(rig.state.read().phase == .recording)
                #expect(checks.withLock { $0 } == 2)
                await rig.waitForDurableAudio()
                rig.clock.advance(by: 2)
                lifecycle.send(.wentToBackground)
                active.withLock { $0 = false }
                try await performWithoutDonation(toggle)
                #expect(await engine.actions == [.stop, .start, .stop])
                #expect(rig.queue.drains.withLock { $0 } == ["test grant"])
            } else {
                await #expect(throws: IntentFailure(.knot(KnotError.appNotInForeground))) {
                    try await performWithoutDonation(toggle)
                }
                #expect(await engine.actions == [.stop])
                #expect(checks.withLock { $0 } == 100)
            }
            #expect(rig.state.read().phase == .idle)
            #expect(confirmations.withLock { $0 } == 1)
        }

        @Test func aSecondToggleWhileStoppingDoesNotRequestForegroundOrRestart() async throws {
            let rig = RecordingIntentRig(activitiesEnabled: false, exposeRecordingState: false)
            defer { rig.preview.remove() }

            _ = try await rig.preview.environment.engine.press(
                Press(.tap, at: rig.clock.now()), recording: CaptureRequest(kind: .voice, surface: .intent),
                action: .start)
            await rig.waitForDurableAudio()
            rig.clock.advance(by: 2)

            let (stopping, stopEntered) = AsyncStream<Void>.makeStream()
            let (resume, releaseStop) = AsyncStream<Void>.makeStream()
            let (finished, stopFinished) = AsyncStream<Void>.makeStream()
            defer { releaseStop.finish() }
            await rig.engine.holdNextStop(entered: stopEntered, until: resume)

            let lifecycle = rig.lifecycle
            let active = Mutex(false)
            let confirmations = Mutex(0)
            let services = RecordingIntentServices(
                hasMicrophonePermission: { true },
                confirmForeground: {
                    confirmations.withLock { $0 += 1 }
                    // If the second toggle requests foreground, finish the stop while it waits.
                    releaseStop.finish()
                    let stopped = await SuiteWait.value("the first toggle to stop before the foreground handoff") {
                        var events = finished.makeAsyncIterator()
                        _ = await events.next()
                        return true
                    }
                    guard stopped == true else { throw CancellationError() }
                    lifecycle.send(.cameForward)
                    active.withLock { $0 = true }
                }, isApplicationActive: { active.withLock { $0 } }, runner: rig.runner)
            let first = ToggleRecordingIntent(manager: rig.preview.manager, services: services)
            first.value = false
            let second = ToggleRecordingIntent(manager: rig.preview.manager, services: services)
            second.value = false

            let firstStop = Task {
                defer {
                    stopEntered.finish()
                    stopFinished.finish()
                }
                try await performWithoutDonation(first)
            }
            defer { firstStop.cancel() }
            let entered = await SuiteWait.value("the first toggle to reach the held stop") {
                var events = stopping.makeAsyncIterator()
                return await events.next() != nil
            }
            try #require(entered == true, "The first toggle exited before reaching the held stop.")

            let secondToggle = Task { try await performWithoutDonation(second) }
            defer { secondToggle.cancel() }
            let secondResult = await SuiteWait.value("the second toggle to return while the stop is held") {
                await secondToggle.result
            }
            releaseStop.finish()
            let firstResult = await SuiteWait.value("the first toggle to finish after the stop is released") {
                await firstStop.result
            }
            try #require(secondResult).get()
            try #require(firstResult).get()

            #expect(confirmations.withLock { $0 } == 0)
            #expect(await rig.engine.actions == [.stop])
            #expect(rig.state.read().phase == .idle)
            #expect(rig.queue.drains.withLock { $0 } == ["test grant"])
        }

        @Test func anActiveAppNeedsNoConfirmationAndAnAccidentalStopSkipsDrain() async throws {
            let rig = RecordingIntentRig(activitiesEnabled: false)
            defer { rig.preview.remove() }
            rig.lifecycle.send(.cameForward)
            let toggle = ToggleRecordingIntent(
                manager: rig.preview.manager,
                services: RecordingIntentServices(
                    hasMicrophonePermission: { true },
                    confirmForeground: { Issue.record("The app was already active") },
                    isApplicationActive: { true }, runner: rig.runner))
            toggle.value = false
            try await performWithoutDonation(toggle)
            #expect(rig.state.read().phase == .recording)
            try await performWithoutDonation(toggle)
            #expect(await rig.engine.actions == [.toggle, .toggle])
            #expect(await rig.engine.lastStoppedOutcome == .discardedEmpty)
            #expect(rig.queue.drains.withLock { $0 }.isEmpty)
        }

        @Test(arguments: [true, false])
        func permissionIsRequestedOnlyInForeground(_ grant: Bool) async throws {
            let rig = RecordingIntentRig()
            defer { rig.preview.remove() }
            let requests = Mutex(0)
            let lifecycle = rig.lifecycle
            let toggle = ToggleRecordingIntent(
                manager: rig.preview.manager,
                services: RecordingIntentServices(
                    hasMicrophonePermission: { false },
                    requestMicrophonePermission: {
                        #expect(lifecycle.isInForeground)
                        requests.withLock { $0 += 1 }
                        return grant
                    },
                    confirmForeground: { lifecycle.send(.cameForward) }, isApplicationActive: { true },
                    runner: rig.runner))
            toggle.value = false
            if grant {
                try await performWithoutDonation(toggle)
                #expect(rig.state.read().phase == .recording)
                try await rig.stop()
            } else {
                await #expect(throws: IntentFailure(.knot(KnotError.microphonePermissionRefused))) {
                    try await performWithoutDonation(toggle)
                }
                #expect(await rig.engine.actions == [.stop])
                #expect(rig.state.read().phase == .idle)
            }
            #expect(requests.withLock { $0 } == 1)
        }

        @Test(arguments: [KnotError.microphonePermissionRefused, KnotError.appNotInForeground])
        func refusedBackgroundPressRetriesOnlyAfterConfirmation(_ refusal: KnotError) async throws {
            let rig = RecordingIntentRig()
            defer { rig.preview.remove() }
            await rig.engine.refuseNextPress(with: refusal)
            let lifecycle = rig.lifecycle
            let intent = StartRecordingIntent(
                manager: rig.preview.manager,
                services: RecordingIntentServices(
                    hasMicrophonePermission: { true },
                    confirmForeground: { lifecycle.send(.cameForward) }, isApplicationActive: { true },
                    runner: rig.runner))
            try await performWithoutDonation(intent)
            #expect(rig.state.read().phase == .recording)
            #expect(await rig.engine.requests.count == 2)
            try await rig.stop()
        }

        @Test func foregroundConfirmationCancellationLeavesNothingOpen() async throws {
            let rig = RecordingIntentRig(activitiesEnabled: false)
            defer { rig.preview.remove() }
            let start = StartRecordingIntent(
                manager: rig.preview.manager,
                services: RecordingIntentServices(
                    hasMicrophonePermission: { true }, confirmForeground: { throw CancellationError() }))
            await #expect(throws: CancellationError.self) { try await performWithoutDonation(start) }
            #expect(await rig.engine.requests.isEmpty)
            #expect(rig.state.read().phase == .idle)
        }
    #endif
}

private struct RecordingIntentRig {
    let preview = IntentRig()
    let state: any RecordingStateStore
    let clock = FakeClock()
    let router = RecordingSurfaceRouter()
    let lifecycle = FakeLifecycle(inForeground: false)
    let queue = WitnessQueue()
    let runner = TestGrant()
    let engine: RecordingEngine
    let states: AsyncStream<CaptureState>

    init(activitiesEnabled: Bool = true, exposeRecordingState: Bool = true) {
        var environment = preview.environment
        state = environment.recordingState
        states = environment.engine.states()
        engine = RecordingEngine(inner: environment.engine)
        environment.engine = engine
        environment.clock = clock
        if !exposeRecordingState { environment.recordingState = UnavailableRecordingStateStore() }
        environment.surfaces = router
        environment.lifecycle = lifecycle
        environment.queue = queue
        let activity = ScriptedRecordingActivity()
        activity.setEnabled(activitiesEnabled)
        environment.recordingActivity = activity
        KnotIntentEnvironment.register(environment, in: preview.manager)
    }

    func waitForDurableAudio() async {
        let states = self.states
        let captureID = state.read().captureID
        let durable = await SuiteWait.value("the recording's first durable audio") {
            for await state in states where state.captureID == captureID && state.durableRevision > 0 { return true }
            return false
        }
        #expect(durable == true)
    }

    func start() async throws {
        #if os(iOS)
            try await performWithoutDonation(StartRecordingIntent(manager: preview.manager, services: services))
        #else
            try await performWithoutDonation(StartRecordingIntent(manager: preview.manager))
        #endif
    }

    func stop() async throws {
        #if os(iOS)
            try await performWithoutDonation(StopRecordingIntent(manager: preview.manager, runner: runner))
        #else
            try await performWithoutDonation(StopRecordingIntent(manager: preview.manager))
        #endif
    }

    #if os(iOS)
        var services: RecordingIntentServices {
            RecordingIntentServices(hasMicrophonePermission: { true }, runner: runner)
        }
        func toggle(value: Bool) async throws {
            let intent = ToggleRecordingIntent(manager: preview.manager, services: services)
            intent.value = value
            try await performWithoutDonation(intent)
        }
    #endif
}

// Observes directional presses while leaving decisions to the real preview engine.
private actor RecordingEngine: CaptureEngine {
    let inner: any CaptureEngine
    private(set) var requests: [CaptureRequest] = []
    private(set) var actions: [PressAction] = []
    private(set) var lastStoppedOutcome: CaptureOutcome?
    private var refusal: KnotError?
    private var nextStop: (entered: AsyncStream<Void>.Continuation, resume: AsyncStream<Void>)?
    private var stopHeld = false

    init(inner: any CaptureEngine) {
        self.inner = inner
    }

    func refuseNextPress(with error: KnotError) { refusal = error }

    func holdNextStop(entered: AsyncStream<Void>.Continuation, until resume: AsyncStream<Void>) {
        nextStop = (entered, resume)
    }

    func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
        -> RecordingPressOutcome
    {
        requests.append(request)
        actions.append(action)
        if let refusal {
            self.refusal = nil
            throw refusal
        }
        // A stop already in progress answers ignored, just like the real engine.
        if stopHeld { return .ignored }
        if action == .stop, let nextStop {
            self.nextStop = nil
            stopHeld = true
            nextStop.entered.yield(())
            var waiting = nextStop.resume.makeAsyncIterator()
            _ = await waiting.next()
            stopHeld = false
        }
        let outcome = try await inner.press(press, recording: request, action: action)
        if case .stopped(let capture) = outcome { lastStoppedOutcome = capture.outcome }
        return outcome
    }

    func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState { try await inner.begin(request) }
    func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState {
        try await inner.update(capture, with: content)
    }
    func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState { try await inner.end(capture) }
    func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState { try await inner.discard(capture) }
    nonisolated func states() -> AsyncStream<CaptureState> { inner.states() }
}

private struct TestGrant: BackgroundRunner {
    let name = "test grant"
    func run(_ work: BackgroundWork) async throws(KnotError) {
        try await work.body { _ in }
    }
}

private final class WitnessQueue: ProcessingQueue {
    let drains = Mutex<[String]>([])

    func resume() async throws(KnotError) {}
    func enqueue(_ segment: SegmentID) async throws(KnotError) {}
    func jobs() -> AsyncStream<Job> { AsyncStream { $0.finish() } }

    func drain(using runner: any BackgroundRunner, progress: @escaping @Sendable (BackgroundProgress) -> Void) async
        -> DrainResult
    {
        do throws(KnotError) {
            try await runner.run(
                BackgroundWork { _ in self.drains.withLock { $0.append(runner.name) } })
            return .idle
        } catch {
            Issue.record("The stop did not receive its background grant: \(error)")
            return .yielded
        }
    }
}
