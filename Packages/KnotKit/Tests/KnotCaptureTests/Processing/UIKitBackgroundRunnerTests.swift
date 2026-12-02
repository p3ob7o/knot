import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotCapture

@Suite @MainActor struct UIKitBackgroundRunnerTests {
    @Test(.tags(.contract))
    func runnerKeepsTheBackgroundRunnerContract() async throws {
        try await BackgroundRunnerContract.run {
            let backend = BackgroundTaskBackend()
            return await BackgroundRunnerSubject(runner: backend.runner, endTimeNow: { await backend.expire() })
        }
    }

    @Test func completionEndsTheGrantAndLogsTheCapture() async throws {
        let backend = BackgroundTaskBackend()
        let sink = RecordingSink()
        let runner = UIKitBackgroundRunner(begin: backend.begin, log: KnotLog(.capture, sink: sink))
        let capture: CaptureID = SeededIDGenerator(clock: FakeClock()).make()
        let ran = Mutex(false)
        try await runner.run(
            BackgroundWork(captureID: capture) { _ in
                #expect(await backend.begins == 1)
                ran.withLock { $0 = true }
            })
        backend.expire()
        #expect(ran.withLock { $0 })
        #expect(backend.ends == 1)
        #expect(sink.lines == ["\(runner.name) capture=\(capture)"])
    }

    @Test func refusedGrantSkipsTheWork() async {
        let backend = BackgroundTaskBackend()
        backend.refuses = true
        let error = await Self.error(
            from: backend.runner, work: BackgroundWork { _ in Issue.record("Work ran without a grant.") })
        #expect(error == .noBackgroundTime)
        #expect(backend.begins == 1)
        #expect(backend.ends == 0)
    }

    @Test func expirationDuringAcquisitionSkipsTheWorkAndEndsTheGrant() async {
        let backend = BackgroundTaskBackend()
        backend.expiresOnBegin = true
        let error = await Self.error(
            from: backend.runner, work: BackgroundWork { _ in Issue.record("Work ran after expiration.") })
        #expect(error == .noBackgroundTime)
        #expect(backend.ends == 1)
    }

    @Test(arguments: [false, true])
    func cancellingWorkEndsTheGrantOnce(expire: Bool) async throws {
        let backend = BackgroundTaskBackend()
        let runner = backend.runner
        let holds = CallHolds()
        holds.hold(1)
        let caller = Task {
            await Self.error(
                from: runner,
                work: BackgroundWork { _ throws(KnotError) in
                    _ = await holds.pass()
                    #expect(Task.isCancelled)
                    throw KnotError.cancelled
                })
        }
        defer {
            caller.cancel()
            holds.releaseAll()
        }
        try #require(await holds.untilHeld(1))
        if expire {
            backend.expire()
            backend.expire()
            #expect(backend.ends == 1, "The expiration callback ends the grant before work unwinds.")
        } else {
            caller.cancel()
        }
        holds.releaseAll()
        let outcome = await SuiteWait.value("the runner to unwind") { await caller.value }
        #expect(outcome??.code == (expire ? KnotError.noBackgroundTime.code : KnotError.cancelled.code))
        #expect(backend.ends == 1)
    }

    @Test func workFailurePropagatesAndEndsTheGrant() async {
        let backend = BackgroundTaskBackend()
        let error = KnotError.transcriptionFailed.with(.init(engineCode: 42))
        let thrown = await Self.error(
            from: backend.runner, work: BackgroundWork { _ throws(KnotError) in throw error })
        #expect(thrown == error)
        #expect(backend.ends == 1)
    }

    private static func error(from runner: UIKitBackgroundRunner, work: BackgroundWork) async -> KnotError? {
        do {
            try await runner.run(work)
            return nil
        } catch {
            return error
        }
    }
}

/// A UIKit grant driven by the test. Its callback may fire during begin or repeatedly.
@MainActor
final class BackgroundTaskBackend {
    private(set) var begins = 0
    private(set) var ends = 0
    var refuses = false
    var didBegin: (@Sendable () -> Void)?
    var expiresOnBegin = false
    private var expiration: (@MainActor () -> Void)?

    var runner: UIKitBackgroundRunner { UIKitBackgroundRunner(begin: begin) }

    func begin(_ expiration: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        begins += 1
        didBegin?()
        guard !refuses else { return nil }
        self.expiration = expiration
        if expiresOnBegin { expire() }
        return { self.ends += 1 }
    }

    func expire() { expiration?() }
}
