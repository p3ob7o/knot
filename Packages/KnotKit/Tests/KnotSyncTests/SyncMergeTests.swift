import Foundation
import KnotCore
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
        let owners = [a.store.database.deviceID, b.store.database.deviceID].sorted()
        let lower = try #require(owners.first)
        let higher = try #require(owners.last)
        let positive = "The winning device cleaned this."
        let date = a.clock.now()
        let winning = try Segment(
            id: segment, noteID: receipt.noteID, kind: .voice, origin: .device(a.store.database.deviceID),
            startedAt: date, endedAt: date, text: positive, textOrigin: .cleaned, rawTranscript: "Synthetic raw",
            processingOwner: equalGenerations ? higher : lower, ownerGeneration: 2, state: .voice(.ready))
        let losing = try Segment(
            id: segment, noteID: receipt.noteID, kind: .voice, origin: .device(a.store.database.deviceID),
            startedAt: date, endedAt: date, text: "The other device cleaned this differently.", textOrigin: .cleaned,
            rawTranscript: "Synthetic raw", processingOwner: equalGenerations ? lower : higher,
            ownerGeneration: equalGenerations ? 2 : 1, state: .voice(.ready))
        try await a.sync()
        await sim.cloud.insert(try WireRecord(.segment(winning, assetUpload: nil)), in: ReplicaSimulation.development)
        try await a.sync()
        await sim.cloud.insert(try WireRecord(.segment(losing, assetUpload: nil)), in: ReplicaSimulation.development)
        try await b.sync()
        try await sim.converge([a, b])

        #expect(try await b.notes.segment(segment)?.text == positive)
        #expect(try await b.notes.segment(segment)?.processingOwner == winning.processingOwner)
        #expect(try await b.notes.segment(segment)?.ownerGeneration == 2)
        #expect(try await b.notes.segment(segment)?.rawTranscript == "Synthetic raw")
        try await sim.checkInvariants([a, b])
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
        let target = try await moved(b, pair.segment, from: pair.note)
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
        #expect(error.code == KnotError.syncServerRecordChanged.code)
        await a.transport.replay(replayed)
        try await a.sync()
        #expect(try await a.notes.segment(pair.segment) == nil)
        #expect(await sim.cloud.records(in: ReplicaSimulation.development)[oldAddress] == nil)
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
        let replicas = try (0..<count).map { try sim.replica($0) }
        var random = SimulationRandom(state: UInt64(count))
        let first = replicas[0]
        var edits: [SegmentID: Set<String>] = [:]
        for round in 0..<6 {
            let now = SimulatedCloud.epoch.addingTimeInterval(Double(180 * (round + 1)))
            for replica in replicas { replica.clock.set(now) }
            let pair = try await sim.capturePair(first)
            try await sim.converge(replicas)
            let shuffled = replicas.shuffled(using: &random)
            let r0 = shuffled[0]
            let r1 = shuffled[1]
            let new = try await moved(r0, pair.segment, from: pair.note)
            _ = try await r0.notes.returnToFormerNote(pair.segment, from: new)
            let left = "Synthetic left edit \(round)"
            let right = "Synthetic right edit \(round)"
            try await r0.edit(pair.segment, left)
            try await r1.edit(pair.segment, right)
            edits[pair.segment] = [left, right]
            _ = try await r0.capture("Synthetic append \(round)", placement: .window)
            r1.clock.advance(by: 20)
            _ = try await r1.notes.delete(.note(pair.note))
            try await sim.converge(replicas.shuffled(using: &random))
            let lead = try #require(try await first.notes.segment(pair.segment))
            let conflicts = try await first.notes.note(lead.noteID)?.segments.filter { $0.conflictOf == pair.segment }
            #expect(conflicts?.count == 1)
            try await sim.checkInvariants(replicas, concurrentEdits: edits)
        }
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
