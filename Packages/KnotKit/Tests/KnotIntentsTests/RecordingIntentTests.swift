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
        let rig = RecordingIntentRig()
        defer { rig.preview.remove() }

        try await rig.stop()
        #expect(await rig.engine.requests.isEmpty)
        try await rig.start()
        let id = try #require(rig.state.read().captureID)
        try await rig.start()
        #expect(rig.state.read().captureID == id)
        #expect(await rig.engine.requests.count == 1)
        #if os(macOS)
            #expect(rig.router.destinations == [.capture, .capture])
        #endif

        try await rig.stop()
        #expect(rig.state.read().phase == .idle)
        try await rig.stop()
        #expect(await rig.engine.requests.count == 2)
        #if os(iOS)
            #expect(rig.queue.drains.withLock { $0 } == ["test grant"])
        #endif
    }

    @Test func aStartDuringRecorderStartupIsIgnored() async throws {
        let rig = RecordingIntentRig()
        defer { rig.preview.remove() }
        rig.state.write(RecordingStateSnapshot(phase: .starting, ownerPID: ProcessInfo.processInfo.processIdentifier))
        try await rig.start()
        #expect(await rig.engine.requests.isEmpty)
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
            try await rig.toggle(value: shown)
            #expect(rig.state.read().phase == .idle)
            #expect(await rig.engine.requests.map(\.placement) == [.window, .window])
            #expect(rig.queue.drains.withLock { $0 } == ["test grant"])
        }

        @Test(arguments: [true, false])
        func activitiesOffRequireAnActiveApp(_ becomesActive: Bool) async throws {
            let rig = RecordingIntentRig(activitiesEnabled: false)
            defer { rig.preview.remove() }
            let confirmations = Mutex(0)
            let lifecycle = rig.lifecycle
            let toggle = ToggleRecordingIntent(
                manager: rig.preview.manager,
                services: RecordingIntentServices(
                    hasMicrophonePermission: { true },
                    confirmForeground: {
                        confirmations.withLock { $0 += 1 }
                        lifecycle.send(.cameForward)
                    }, isApplicationActive: { becomesActive }, runner: rig.runner))
            toggle.value = false
            if becomesActive {
                try await performWithoutDonation(toggle)
                #expect(rig.state.read().phase == .recording)
                // A stop with Activities disabled needs no foreground handoff.
                rig.lifecycle.send(.wentToBackground)
                try await performWithoutDonation(toggle)
            } else {
                await #expect(throws: IntentFailure(.knot(KnotError.appNotInForeground))) {
                    try await performWithoutDonation(toggle)
                }
                #expect(await rig.engine.requests.isEmpty)
            }
            #expect(rig.state.read().phase == .idle)
            #expect(confirmations.withLock { $0 } == 1)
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
                #expect(await rig.engine.requests.isEmpty)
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
    let state = InMemoryRecordingStateStore()
    let router = RecordingSurfaceRouter()
    let lifecycle = FakeLifecycle(inForeground: false)
    let queue = WitnessQueue()
    let runner = TestGrant()
    let engine: RecordingEngine

    init(activitiesEnabled: Bool = true) {
        var environment = preview.environment
        engine = RecordingEngine(inner: environment.engine, state: state)
        environment.engine = engine
        environment.recordingState = state
        environment.surfaces = router
        environment.lifecycle = lifecycle
        environment.queue = queue
        let activity = ScriptedRecordingActivity()
        activity.setEnabled(activitiesEnabled)
        environment.recordingActivity = activity
        KnotIntentEnvironment.register(environment, in: preview.manager)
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

// Preview's scripted recorder has no snapshot store. Mirror the outcomes of its real engine
// the way the live recorder publishes them, with no delay or hardware input.
private actor RecordingEngine: CaptureEngine {
    let inner: any CaptureEngine
    let state: InMemoryRecordingStateStore
    private(set) var requests: [CaptureRequest] = []
    private var refusal: KnotError?

    init(inner: any CaptureEngine, state: InMemoryRecordingStateStore) {
        self.inner = inner
        self.state = state
    }

    func refuseNextPress(with error: KnotError) { refusal = error }

    func press(_ press: Press, recording request: CaptureRequest) async throws(KnotError) -> RecordingPressOutcome {
        requests.append(request)
        if let refusal {
            self.refusal = nil
            throw refusal
        }
        let outcome = try await inner.press(press, recording: request)
        switch outcome {
        case .started(let capture):
            state.write(
                RecordingStateSnapshot(
                    phase: .recording, captureID: capture.captureID, startedAt: press.at, heartbeat: press.at,
                    ownerPID: ProcessInfo.processInfo.processIdentifier))
        case .stopped:
            state.write(.idle)
        case .ignored:
            break
        }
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
