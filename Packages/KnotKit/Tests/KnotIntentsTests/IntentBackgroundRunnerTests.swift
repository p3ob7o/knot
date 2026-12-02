import AppIntents
import Foundation
import KnotCore
import Synchronization
import Testing

@testable import KnotIntents

@Suite struct IntentBackgroundRunnerTests {
    private struct TestIntent: LongRunningIntent, CancellableIntent {
        static let title: LocalizedStringResource = "Test Background Grant"
        func perform() async throws -> some IntentResult { .result() }
    }

    @Test func reportsJobProgressInsideTheGrant() async throws {
        let progress = Progress()
        let work = BackgroundWork { report in
            #expect(progress.totalUnitCount == 100)
            report(BackgroundProgress(fraction: 0.25, step: .transcribe))
            #expect(progress.completedUnitCount == 25)
            #expect(progress.localizedDescription == "Transcribing")
            report(BackgroundProgress(fraction: 0.75, step: .clean))
            #expect(progress.completedUnitCount == 75)
            #expect(progress.localizedDescription == "Cleaning up")
        }
        try await IntentBackgroundRunner<TestIntent>.run(work, progress: progress) { operation, _ in
            try await operation()
        }
        #expect(progress.completedUnitCount == 100)
    }

    @Test func aGrantThatReturnsEarlyCancelsAndJoinsTheWork() async {
        let (entered, entry) = AsyncStream<Void>.makeStream()
        let (waiting, hold) = AsyncStream<Void>.makeStream()
        defer { hold.finish() }
        let exited = Mutex(false)
        let work = BackgroundWork { _ throws(KnotError) in
            defer { exited.withLock { $0 = true } }
            entry.yield(())
            var stream = waiting.makeAsyncIterator()
            _ = await stream.next()
            #expect(Task.isCancelled)
            throw KnotError.cancelled
        }

        await #expect(throws: KnotError.cancelled) {
            try await IntentBackgroundRunner<TestIntent>.run(work, progress: Progress()) { operation, _ in
                Task { try? await operation() }
                var stream = entered.makeAsyncIterator()
                _ = await stream.next()
            }
        }
        #expect(exited.withLock { $0 })
    }

    @Test(arguments: [
        (IntentCancellationReason.timeout, KnotError.noBackgroundTime),
        (IntentCancellationReason.userCancelled, KnotError.cancelled),
    ])
    func cancellationYieldsTheWork(_ reason: IntentCancellationReason, _ expected: KnotError) async {
        let progress = Progress()
        let (entered, entry) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let work = BackgroundWork { _ throws(KnotError) in
            entry.yield(())
            var waiting = resume.makeAsyncIterator()
            _ = await waiting.next()
            #expect(Task.isCancelled)
            throw KnotError.cancelled
        }
        await #expect(throws: expected) {
            try await IntentBackgroundRunner<TestIntent>.run(work, progress: progress) { operation, cancel in
                async let running: Void = operation()
                var waiting = entered.makeAsyncIterator()
                _ = await waiting.next()
                cancel(reason)
                release.finish()
                try await running
            }
        }
        #expect(progress.completedUnitCount == 0)
    }
}
