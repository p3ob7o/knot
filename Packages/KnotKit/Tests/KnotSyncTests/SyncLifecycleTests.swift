import KnotCore
import KnotStore
import Testing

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
}

private actor StartupFault {
    private var first = true

    func take() -> Bool {
        defer { first = false }
        return first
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
