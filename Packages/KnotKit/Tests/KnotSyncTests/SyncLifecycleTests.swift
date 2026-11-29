import Dispatch
import Foundation
import KnotCore
import Testing

@testable import KnotStore
@testable import KnotSync

@Suite struct SyncLifecycleTests {
    @Test(arguments: [true, false])
    func failedStartupCanBeRetried(explicitStart: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let fault = StartupFault()
        let engine = SyncCore(
            repository: replica.store.sync, transport: replica.transport, clock: replica.clock,
            beginRun: { () throws(KnotError) in
                if await fault.take() { throw .syncTransient }
                return try await replica.store.sync.beginRun()
            })
        await engine.start()
        var status = engine.statusUpdates().makeAsyncIterator()
        #expect(await status.next() == .failed(KnotError.syncTransient.code))
        if explicitStart { await engine.start() }
        try await engine.syncNow()
        #expect(await replica.transport.operations() == [.fetch(inventory: true)])
    }

    @Test func concurrentStartsWaitForTheSameInitialization() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let gate = LifecycleGate()
        let joining = LifecycleGate()
        let engine = SyncCore(
            repository: replica.store.sync, transport: replica.transport, clock: replica.clock,
            beginRun: { () throws(KnotError) in
                await gate.hold()
                return try await replica.store.sync.beginRun()
            }, joiningStartup: { await joining.hold() })
        let first = Task { await engine.start() }
        await gate.reached()
        let second = Task {
            await engine.start()
            #expect(await engine.generation != nil)
        }
        await joining.reached()
        await joining.release()
        await gate.release()
        await first.value
        await second.value
        #expect(await gate.entries == 1)
    }

    @Test func queuedStartCannotEscapeAnOverlappingStop() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let gate = LifecycleGate()
        let engine = SyncCore(
            repository: replica.store.sync, transport: replica.transport, clock: replica.clock,
            endRun: { (generation) throws(KnotError) in
                await gate.hold()
                try await replica.store.sync.stop(generation)
            })
        await engine.start()
        let first = Task { await engine.stop() }
        await gate.reached()
        let restart = Task { await engine.start() }
        // Observe the reserved restart before requesting the next stop.
        while !(await engine.isStarting) { await Task.yield() }
        let second = Task { await engine.stop() }
        while await engine.isStarting { await Task.yield() }
        await gate.release()
        await first.value
        await restart.value
        await second.value
        var status = engine.statusUpdates().makeAsyncIterator()
        #expect(await status.next() == .off)
        #expect(await engine.generation == nil)
    }

    @Test func accountEventDuringBlockedRebindStopsThePendingSend() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        _ = try await replica.capture("Pending while the account event arrives")
        let generation = try await replica.fence()
        let (writerEntered, continuation) = AsyncStream<Void>.makeStream()
        let releaseWriter = DispatchSemaphore(value: 0)
        let writer = Task {
            try await replica.notes.write { _ in
                continuation.yield()
                _ = releaseWriter.wait(timeout: .now() + .seconds(10))
                return .commit(())
            }
        }
        var entered = writerEntered.makeAsyncIterator()
        await entered.next()
        let sync = Task { try await replica.core.syncNow() }
        while await replica.core.fenceChange == nil { await Task.yield() }
        let pause = Task { try await replica.core.pause(.accountChanged, generation: generation) }
        while await replica.core.pauseWork == nil { await Task.yield() }
        // The transport still reports the old account when the event arrives.
        releaseWriter.signal()
        try await writer.value
        try await sync.value
        try await pause.value
        #expect(await replica.status() == .paused(.accountChanged))
        #expect(await replica.transport.operations() == [.fetch(inventory: true)])
        #expect(try await replica.store.sync.diagnostics().pending == 2)
    }

    @Test func startupDefersAccountEventsAndIgnoresEarlyConsent() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        try await replica.store.sync.setQuestion(.restoredStore, generation: replica.fence())
        await replica.core.stop()
        let gate = LifecycleGate()
        await replica.transport.onNextDestination { await gate.hold() }
        let start = Task { await replica.core.start() }
        await gate.reached()
        let fence = try await replica.fence()
        await replica.core.answer(.restoredStore, .upload)
        #expect(try await replica.store.sync.question() == .restoredStore)
        try await replica.core.pause(.accountChanged, generation: fence)
        let next = SyncDestination(account: "synthetic-startup-account", environment: .development)
        await replica.transport.changeDestination(next)
        await gate.release()
        await start.value
        _ = await replica.core.pauseWork?.task.value
        #expect(await replica.status() == .paused(.accountChanged))
        #expect(try await replica.fence() != fence)
        await replica.core.stop()
        #expect(await replica.status() == .off)
    }

    @Test(arguments: [[KnotError.syncTransient], [.storeBusy, .storeBusy]])
    func stopRetriesTransientFailureBeforeReturning(failures: [KnotError]) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let fault = StartupFault(count: failures.count)
        let engine = SyncCore(
            repository: replica.store.sync, transport: replica.transport, clock: replica.clock,
            endRun: { (generation) throws(KnotError) in
                if let index = await fault.takeIndex() { throw failures[index] }
                try await replica.store.sync.stop(generation)
            })
        await engine.start()
        try await engine.syncNow()
        let fence = try #require(await engine.generation)
        await engine.stop()
        do {
            try await replica.store.sync.saveEngineState(Data([5]), generation: fence)
            Issue.record("The stopped generation accepted a checkpoint.")
        } catch {
            #expect(error.code == KnotError.cancelled.code)
        }
    }
}

private actor StartupFault {
    private let count: Int
    private var next = 0

    init(count: Int = 1) { self.count = count }

    func take() -> Bool { takeIndex() != nil }

    func takeIndex() -> Int? {
        guard next < count else { return nil }
        defer { next += 1 }
        return next
    }
}

private actor LifecycleGate {
    private(set) var entries = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func hold() async {
        entries += 1
        await withCheckedContinuation { continuation in
            waiting = continuation
            observer?.resume()
            observer = nil
        }
    }

    func reached() async {
        if waiting != nil { return }
        await withCheckedContinuation { observer = $0 }
    }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}
