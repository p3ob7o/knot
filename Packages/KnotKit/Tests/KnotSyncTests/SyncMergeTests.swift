import Foundation
import KnotCore
import KnotFakes
import KnotStore
import KnotTestSupport
import Testing

@testable import KnotSync

@Suite struct SyncMergeTests {
    /// two-devices-finish-the-same-recording
    @Test("two-devices-finish-the-same-recording", .tags(.named))
    func winningGenerationKeepsItsResult() async throws {
        try await ownershipRace(equalGenerations: false)
    }

    /// simulation-two-devices-same-recording-same-generation
    @Test("simulation-two-devices-same-recording-same-generation", .tags(.named))
    func ownerIDBreaksSameGenerationTie() async throws {
        try await ownershipRace(equalGenerations: true)
    }

    private func ownershipRace(equalGenerations: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let receipt = try await a.capture("A note with a voice segment")
        let segment: SegmentID = a.ids.make()
        let date = a.clock.now()
        try await sim.converge([a, b])

        let initial = try Segment(
            id: segment, noteID: receipt.noteID, kind: .voice, origin: .device(a.store.database.deviceID),
            startedAt: date, endedAt: date, text: "Synthetic raw", textOrigin: .rawTranscript,
            rawTranscript: "Synthetic raw", processingOwner: a.store.database.deviceID, state: .voice(.cleaning),
            assetID: a.ids.make())
        await sim.cloud.insert(
            try WireRecord(.segment(initial, assetUpload: .published)), in: ReplicaSimulation.development)
        try await sim.converge([a, b])

        let owners = [a, b].sorted { $0.store.database.deviceID < $1.store.database.deviceID }
        let winner = equalGenerations ? owners[1] : owners[0]
        let loser = equalGenerations ? owners[0] : owners[1]
        let winningJob = try await takeOver(winner, segment: segment, generation: 2)
        let losingJob = try await takeOver(loser, segment: segment, generation: equalGenerations ? 2 : 1)
        let winningText = "The winning device cleaned this."
        let winningResult = cleanup(winningText)
        let losingResult = cleanup("The other device cleaned this differently.")
        #expect(try await winner.notes.applyCleanup(winningResult, to: segment, execution: winningJob).textReplaced)
        #expect(try await loser.notes.applyCleanup(losingResult, to: segment, execution: losingJob).textReplaced)
        try await sim.converge([loser, winner])
        do {
            _ = try await loser.notes.applyCleanup(losingResult, to: segment, execution: losingJob)
            Issue.record("The superseded worker published a second result.")
        } catch {
            #expect(error.code == KnotError.revisionStale.code)
        }
        #expect(try await loser.notes.segment(segment)?.text == winningText)
        #expect(try await loser.notes.segment(segment)?.processingOwner == winner.store.database.deviceID)
        #expect(try await loser.notes.segment(segment)?.ownerGeneration == 2)
        #expect(try await loser.notes.segment(segment)?.rawTranscript == "Synthetic raw")
        try await sim.checkInvariants([a, b])
    }

    private func takeOver(_ replica: Replica, segment: SegmentID, generation: Int) async throws -> Job {
        let read = try #require(try await replica.notes.segment(segment))
        var note = try #require(try await replica.notes.note(read.noteID))
        let index = try #require(note.segments.firstIndex { $0.id == segment })
        // Use the store's fixture entry point for the local ownership change. Completion
        // and stale execution rejection both go through the production job APIs.
        note.segments[index].processingOwner = replica.store.database.deviceID
        note.segments[index].ownerGeneration = generation
        try await replica.notes.seed([note])
        var job = try await replica.notes.saveJob(Job(id: .clean(of: segment), segmentID: segment, kind: .clean))
        job.state = .running
        return try await replica.notes.saveJob(job)
    }

    private func cleanup(_ text: String) -> CleanupResult {
        CleanupResult(
            outcome: .cleaned(body: text), title: nil,
            provenance: CleanupProvenance(osBuild: "synthetic"), modelName: "synthetic")
    }

    /// segment-moved-on-two-devices-before-sync
    @Test("segment-moved-on-two-devices-before-sync", .tags(.named))
    func simultaneousMovesChooseTheGreaterNoteID() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let pair = try await sim.capturePair(a)
        try await sim.converge([a, b])
        let left = try await moved(a, pair.segment, from: pair.note)
        let right = try await moved(b, pair.segment, from: pair.note)
        try await sim.converge([a, b])
        let winner = max(left, right)
        let empty = try #require(try await b.notes.note(min(left, right)))
        #expect(try await a.notes.segment(pair.segment)?.noteID == winner)
        #expect(empty.note.deletedAt == nil)
        #expect(!empty.isShown)
        try await sim.checkInvariants([a, b])
    }

    /// move-meets-delete-of-note-it-left
    @Test("move-meets-delete-of-note-it-left", .tags(.named), arguments: [true, false])
    func aMovedSegmentSurvivesTheFormerNotesDelete(deleteFirst: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let pair = try await sim.capturePair(a)
        try await sim.converge([a, b])
        let next = try await moved(a, pair.segment, from: pair.note)
        _ = try await b.notes.delete(.note(pair.note))
        try await sim.converge(deleteFirst ? [b, a] : [a, b])
        #expect(try await a.notes.segment(pair.segment)?.noteID == next)
        #expect(try await a.notes.note(next)?.isShown == true)
        #expect(try await a.notes.note(pair.note)?.note.deletedAt != nil)
        try await sim.checkInvariants([a, b])
    }

    /// undo-returns-segment-to-note-deleted-elsewhere
    @Test("undo-returns-segment-to-note-deleted-elsewhere", .tags(.named))
    func returnedSegmentStaysWithDeletedNote() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let pair = try await sim.capturePair(a)
        try await sim.converge([a, b])
        let next = try await moved(a, pair.segment, from: pair.note)
        try await sim.converge([a, b])
        _ = try await a.notes.returnToFormerNote(pair.segment, from: next)
        b.clock.advance(by: 10)
        _ = try await b.notes.delete(.note(pair.note))
        try await sim.converge([b, a])
        #expect(try await a.notes.segment(pair.segment)?.noteID == pair.note)
        #expect(try await a.notes.note(pair.note)?.note.deletedAt != nil)
        #expect(try await a.notes.note(next)?.isShown == false)
        try await sim.checkInvariants([a, b])
    }

    /// move-arrives-after-the-purge
    @Test("move-arrives-after-the-purge", .tags(.named))
    func purgedSegmentCannotBeResurrectedByDelayedMove() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let pair = try await sim.capturePair(a)
        try await sim.converge([a, b])
        let original = try #require(try await a.notes.note(pair.note))
        let purged = Set(
            [WireAddress(.note, pair.note.description)]
                + original.segments.map { WireAddress(.segment, $0.id.description) })
        _ = try await a.notes.delete(.note(pair.note))
        try await a.sync()
        await sim.cloud.advance(days: 31)
        // Supply a server event in Stream without delivering B's pending move.
        let marker: NoteID = a.ids.make()
        await sim.cloud.insert(
            try WireRecord(.note(Note(id: marker, createdAt: a.clock.now()))), in: ReplicaSimulation.development)
        try await a.sync()
        a.clock.advance(by: 31 * 86_400)
        _ = try await a.notes.purge(before: a.clock.now())
        #expect(try await a.notes.segment(pair.segment) == nil)
        let oldAddress = WireAddress(.segment, pair.segment.description)
        let replayed = try #require(await sim.cloud.records(in: ReplicaSimulation.development)[oldAddress])
        try await a.sync()
        #expect(await sim.cloud.records(in: ReplicaSimulation.development)[oldAddress] == nil)

        b.clock.advance(by: 31 * 86_400)
        let target = try await moved(b, pair.segment, from: pair.note)
        let delayed = try #require(try await b.notes.segment(pair.segment)?.segment)
        #expect(delayed.noteID == target)
        let scope = StreamScope(
            destination: ReplicaSimulation.development,
            identity: try #require(try await b.store.sync.zoneIdentity(generation: b.fence())))
        let attempted = try WireRecord(.segment(delayed, assetUpload: nil), systemFields: replayed.record.systemFields)
        let result = try await sim.cloud.send([.save(attempted)], in: scope)
        guard case .rejected(let error) = result[oldAddress] else {
            Issue.record("A stale move recreated a purged record.")
            return
        }
        #expect(error.code == KnotError.syncUnknownItem.code)
        await a.transport.replay(replayed)
        try await a.sync()
        #expect(try await a.notes.segment(pair.segment) == nil)
        #expect(await sim.cloud.records(in: ReplicaSimulation.development)[oldAddress] == nil)
        let before = await b.transport.operations().count
        try await b.sync()
        #expect(await b.transport.operations().dropFirst(before).first == .fetch(inventory: true))
        #expect(try await b.notes.segment(pair.segment)?.deletedAt != nil)
        #expect(try await b.notes.note(target)?.isShown == false)
        #expect(try await b.store.sync.diagnostics().pending == 0)
        let remote = await sim.cloud.records(in: ReplicaSimulation.development)
        #expect(purged.allSatisfy { remote[$0] == nil })
        #expect(remote[WireAddress(.note, target.description)] == nil)
        try await sim.converge([a, b])
        try await sim.checkInvariants([a, b], excludingPurged: purged, localOnlyEmptyNotes: [target])
        let visibleOnA = try await a.notes.stream(after: nil, limit: 100).notes.map(\.note.id)
        let visibleOnB = try await b.notes.stream(after: nil, limit: 100).notes.map(\.note.id)
        #expect(visibleOnA == visibleOnB)

        await sim.cloud.advance(days: 31)
        for replica in [a, b] { replica.clock.advance(by: 31 * 86_400) }
        // A fresh server modification advances both replicas' tombstone clock.
        _ = try await a.capture("Keep this note after the final physical purge")
        try await sim.converge([a, b])
        for replica in [a, b] { _ = try await replica.notes.purge(before: replica.clock.now()) }
        try await sim.converge([a, b])
        #expect(try await b.notes.note(target) == nil)
        #expect(try await b.notes.note(pair.note) == nil)
        #expect(try await b.notes.segment(pair.segment) == nil)
        #expect(try await a.snapshot() == b.snapshot())
        try await sim.checkInvariants([a, b], excludingPurged: purged)
    }

    /// merge-result-must-be-uploaded
    @Test("merge-result-must-be-uploaded", .tags(.named))
    func losingHumanEditUploadsOneTextOnlyCopy() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let receipt = try await a.capture("Common text")
        let segment = try #require(receipt.segmentIDs.first)
        try await sim.converge([a, b])
        try await a.edit(segment, "First human edit")
        try await b.edit(segment, "Second human edit")
        try await sim.converge([a, b])
        let note = try #require(try await a.notes.note(receipt.noteID))
        let copy = try #require(note.segments.first { $0.conflictOf == segment })
        #expect(note.segments.filter { $0.conflictOf != nil }.count == 1)
        #expect(copy.text == "Second human edit")
        #expect(copy.assetID == nil)
        #expect(try await a.notes.segment(segment)?.text == "First human edit")
        #expect(await sim.cloud.acknowledged().contains(WireAddress(.segment, copy.id.description)))
        try await sim.checkInvariants([a, b], concurrentEdits: [segment: ["First human edit", "Second human edit"]])
    }

    /// replica-simulation-two-and-three-replicas
    @Test("replica-simulation-two-and-three-replicas", .tags(.named), arguments: [2, 3])
    func seededInterleavingsCheckAllInvariants(_ count: Int) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let installs = (0..<count).map { _ in FakeInstallIdentity() }
        var replicas = try installs.indices.map { try sim.replica($0, install: installs[$0]) }
        var random = SimulationRandom(state: UInt64(count))
        let disturbances = Disturbance.allCases.shuffled(using: &random)
        var edits: [SegmentID: Set<String>] = [:]
        var purged: Set<WireAddress> = []
        for (round, disturbance) in disturbances.enumerated() {
            let now = SimulatedCloud.epoch.addingTimeInterval(Double(180 * (round + 1)))
            for (index, replica) in replicas.enumerated() {
                replica.clock.set(now)
                _ = try await replica.capture("Independent capture \(round)-\(index)")
            }
            let settingsReplica = replicas.randomElement(using: &random) ?? replicas[0]
            var settings = try await settingsReplica.store.settings.load()
            settings.cleanupEnabled.toggle()
            try await settingsReplica.store.settings.applySynced(settings)
            try await sim.converge(replicas.shuffled(using: &random))
            let shuffled = replicas.shuffled(using: &random)
            let r0 = shuffled[0]
            let r1 = shuffled[1]
            r0.clock.advance(by: 2)
            let pair = try await sim.capturePair(r0)
            try await sim.converge(replicas.shuffled(using: &random))
            let new = try await moved(r0, pair.segment, from: pair.note)
            _ = try await moved(r1, pair.segment, from: pair.note)
            if round == 0 || Bool.random(using: &random) { try await r0.sync() }
            _ = try await r0.notes.returnToFormerNote(pair.segment, from: new)
            try await sim.converge(replicas.shuffled(using: &random))

            let left = "Synthetic left edit \(round)"
            let right = "Synthetic right edit \(round)"
            try await r0.edit(pair.segment, left)
            try await r1.edit(pair.segment, right)
            edits[pair.segment] = [left, right]
            r1.clock.set(now.addingTimeInterval(20))
            _ = try await r1.notes.delete(.note(pair.note))
            r0.clock.set(now.addingTimeInterval(25))
            let late = try await r0.capture("Synthetic late append \(round)", placement: .window)
            #expect(late.noteID == pair.note)
            try await sim.converge(replicas.shuffled(using: &random))
            let lead = try #require(try await r0.notes.segment(pair.segment))
            let conflicts = try await r0.notes.note(lead.noteID)?.segments.filter { $0.conflictOf == pair.segment }
            #expect(conflicts?.count == 1)

            let index = Int.random(in: replicas.indices, using: &random)
            let destination = ReplicaSimulation.development
            switch disturbance {
            case .restart:
                let device = replicas[index].store.database.deviceID
                await replicas[index].core.stop()
                try replicas[index].store.database.close()
                replicas[index] = try sim.replica(index, install: installs[index])
                replicas[index].clock.set(now.addingTimeInterval(25))
                try await replicas[index].sync()
                #expect(replicas[index].store.database.deviceID == device)
                #expect(await replicas[index].transport.operations().first == .fetch(inventory: false))
            case .zoneReplacement:
                await sim.cloud.removeStream(destination, reason: .deleted)
                _ = await sim.cloud.create(destination)
                for replica in replicas.shuffled(using: &random) {
                    try await replica.sync()
                    #expect(await replica.status() == .paused(.zoneRemoved(.deleted)))
                    await replica.core.answer(.zoneRemoved(.deleted), .upload)
                }
            case .clockSkew:
                replicas[index].clock.advance(by: 40 * 86_400)
                try await replicas[index].sync()
                replicas[index].clock.set(now.addingTimeInterval(25))
            case .purge:
                let disposable = try await r0.capture("Acknowledged before its server purge")
                let keys =
                    [WireAddress(.note, disposable.noteID.description)]
                    + disposable.segmentIDs.map { WireAddress(.segment, $0.description) }
                try await sim.converge(replicas)
                _ = try await r0.notes.delete(.note(disposable.noteID))
                try await sim.converge(replicas)
                await sim.cloud.advance(days: 31)
                await sim.cloud.purge(keys, in: destination, keepHistory: true)
                purged.formUnion(keys)
            }
            try await sim.converge(replicas.shuffled(using: &random))
            try await sim.checkInvariants(replicas, concurrentEdits: edits, excludingPurged: purged)
        }
    }

    private enum Disturbance: CaseIterable {
        case restart, zoneReplacement, clockSkew, purge
    }

    /// simulation-every-order-move-undo-delete-three-replicas
    @Test("simulation-every-order-move-undo-delete-three-replicas", .tags(.named), arguments: permutations)
    func everyDeliveryOrder(_ order: [Int]) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replicas = try (0..<3).map { try sim.replica($0) }
        let a = replicas[0]
        let b = replicas[1]
        let c = replicas[2]
        let pair = try await sim.capturePair(a)
        try await sim.converge(replicas)
        let destination = ReplicaSimulation.development
        let segment = WireAddress(.segment, pair.segment.description)
        let note = WireAddress(.note, pair.note.description)
        let firstMove = try await moved(a, pair.segment, from: pair.note)
        try await a.sync()
        let moveRecord = try #require(await sim.cloud.records(in: destination)[segment])

        _ = try await a.notes.returnToFormerNote(pair.segment, from: firstMove)
        try await a.sync()
        let undoRecord = try #require(await sim.cloud.records(in: destination)[segment])

        c.clock.advance(by: 20)
        _ = try await c.notes.delete(.note(pair.note))
        try await c.sync()
        let deleteRecord = try #require(await sim.cloud.records(in: destination)[note])

        // B has seen none of the three operations. Replay the actual saved versions
        // in every possible delivery order, including the stale move after its return.
        let changes = [moveRecord, undoRecord, deleteRecord]
        await b.transport.deliverNextFetch(inOrder: order.map { changes[$0] })
        try await b.sync()
        try await sim.converge(replicas)
        #expect(try await b.notes.segment(pair.segment)?.noteID == pair.note)
        #expect(try await a.notes.segment(pair.segment)?.noteGeneration == 2)
        #expect(try await a.notes.note(pair.note)?.isShown == false)
        try await sim.checkInvariants(replicas)
    }

    static let permutations = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]

    /// simulation-segments-added-to-deleted-note-land-together
    @Test("simulation-segments-added-to-deleted-note-land-together", .tags(.named))
    func appendsFindOneDerivedNote() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let c = try sim.replica(2)
        let original = try await a.capture("Before deletion")
        try await sim.converge([a, b, c])
        _ = try await a.notes.delete(.note(original.noteID))
        b.clock.advance(by: 10)
        c.clock.advance(by: 11)
        let late1 = try await b.capture("First late addition", placement: .window)
        let late2 = try await c.capture("Second late addition", placement: .window)
        #expect(late1.noteID == original.noteID)
        #expect(late2.noteID == original.noteID)
        try await sim.converge([a, b, c])
        let successor = try #require(try await a.notes.note(NoteID.successor(ofDeleted: original.noteID)))
        #expect(Set(successor.liveSegments.map(\.id)) == Set(late1.segmentIDs + late2.segmentIDs))
        try await sim.checkInvariants([a, b, c])
    }

    private func moved(_ replica: Replica, _ segment: SegmentID, from note: NoteID) async throws -> NoteID {
        let result = try await replica.notes.move(segment, from: note)
        guard case .moved(let outcome) = result else { throw KnotError.unexpected }
        return outcome.to.note.id
    }
}
