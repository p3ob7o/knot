import KnotCore
import KnotTestSupport
import Testing

@testable import KnotSync

@Suite struct SimulationRecoveryTests {
    /// simulation-zone-removed-and-made-again
    @Test("simulation-zone-removed-and-made-again", .tags(.named))
    func replacementZoneKeepsNotesAndRequiresConsentOnlyOnKnownReplica() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let c = try sim.replica(2)
        let receipt = try await a.capture("Keep this through zone recreation")
        let destination = ReplicaSimulation.development
        try await sim.converge([a, b])
        let original = await sim.cloud.observe(destination)
        await sim.cloud.removeStream(destination, reason: .deleted)
        try await c.sync()
        #expect(await sim.cloud.observe(destination) != original)
        for replica in [a, b] {
            try await replica.sync()
            #expect(await replica.status() == .paused(.zoneRemoved(.deleted)))
            #expect(try await replica.notes.note(receipt.noteID)?.isShown == true)
            await replica.core.answer(.zoneRemoved(.deleted), .upload)
        }
        try await sim.converge([a, b, c])
        try await sim.checkInvariants([a, b, c])
    }

    /// simulation-replicas-upload-after-environment-change
    @Test("simulation-replicas-upload-after-environment-change", .tags(.named))
    func environmentChangeRequeuesAllReplicas() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replicas = try (0..<3).map { try sim.replica($0) }
        for (index, replica) in replicas.enumerated() {
            _ = try await replica.capture("Synthetic device \(index)")
        }
        try await sim.converge(replicas)
        let before = await sim.cloud.records(in: ReplicaSimulation.development)
        for replica in replicas {
            await replica.transport.changeDestination(ReplicaSimulation.production)
            try await replica.sync()
            #expect(await replica.status() == .paused(.environmentChanged))
            #expect(try await replica.store.sync.engineState(generation: replica.fence()) == nil)
            await replica.core.answer(.environmentChanged, .upload)
            #expect(try await replica.store.sync.diagnostics().pending == 6)
        }
        try await sim.converge(replicas, destination: ReplicaSimulation.production)
        #expect(await sim.cloud.records(in: ReplicaSimulation.development) == before)
        try await sim.checkInvariants(replicas, destination: ReplicaSimulation.production)
    }

    /// simulation-replica-clock-forty-days-ahead
    @Test("simulation-replica-clock-forty-days-ahead", .tags(.named))
    func fastClockDoesNotPurgeRecentlySyncedDelete() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let receipt = try await a.capture("Recently deleted on the server")
        try await sim.converge([a, b])
        _ = try await a.notes.delete(.note(receipt.noteID))
        try await a.sync()
        b.clock.advance(by: 40 * 86_400)
        try await b.sync()
        #expect(await b.transport.operations().filter { $0 == .fetch(inventory: true) }.count == 2)
        _ = try await b.notes.purge(before: b.clock.now())
        #expect(try await b.notes.note(receipt.noteID)?.note.deletedAt != nil)
        try await sim.checkInvariants([a, b])
    }
}
