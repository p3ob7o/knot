import KnotCore
import KnotTestSupport
import Testing

@testable import KnotSync

@Suite struct SyncCoreContractTests {
    @Test func contractOnSQLite() async throws {
        let simulation = try ReplicaSimulation()
        defer { simulation.close() }
        let replica = try simulation.replica(0)
        let stale = try await replica.store.sync.beginRun()
        try await SyncEngineContract.run {
            SyncEngineSubject(
                engine: replica.core,
                setPending: { count in
                    do {
                        #expect(count == 3)
                        _ = try await replica.capture("Synthetic first")
                        _ = try await replica.capture("Synthetic append", placement: .window)
                    } catch { Issue.record("Unable to seed pending records: \(error)") }
                },
                pause: { question in
                    guard let generation = await replica.core.generation else { return }
                    do { try await replica.core.pause(question, generation: generation) } catch {
                        Issue.record("Unable to deliver a question: \(error)")
                    }
                },
                failNextSync: { await replica.transport.failNextFetch($0) },
                zoneMissingOnNextSend: { reason in
                    do { _ = try await replica.capture("Pending before a zone loss") } catch {
                        Issue.record("Unable to seed pending records: \(error)")
                    }
                    await replica.transport.loseOnNextSend(reason)
                },
                pauseDuringNextSync: { question in
                    do { _ = try await replica.capture("Pause while completing this send") } catch {
                        Issue.record("Unable to seed pending records: \(error)")
                    }
                    await replica.transport.afterNextSend { () throws(KnotError) in
                        if let generation = await replica.core.generation {
                            try await replica.core.pause(question, generation: generation)
                        }
                    }
                },
                deliverLateEvent: { try? await replica.core.pause(.signedOut, generation: stale) })
        }
    }
}
