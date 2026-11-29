import Foundation
import GRDB
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotStore

extension SyncStoreTests {
    @Test(arguments: [true, false])
    func aFetchedEchoProtectsAnUnacknowledgedDeleteFromAFastClock(isNote: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let recorded = try await replica.record()
        let id = try #require(recorded.segmentIDs.first)
        _ = try await replica.notes.delete(isNote ? .note(recorded.noteID) : .segment(id))
        let value: SyncValue
        if isNote {
            value = .note(try #require(await replica.notes.note(recorded.noteID)?.note))
        } else {
            value = .segment(try #require(await replica.notes.segment(id)?.segment), assetUpload: nil)
        }
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(value, minute: 2)], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        replica.captures.clock.advance(by: 40 * 86_400)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.note(recorded.noteID) != nil)
        #expect(try await replica.notes.segment(id) != nil)
    }

    @Test func heldHardDeleteAgesTheActualLocalDateAndCreatesNoClockForAMissingRecord() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        _ = try await replica.notes.delete(.note(receipt.noteID))
        let old = try #require(await replica.notes.note(receipt.noteID)?.note.deletedAt)
        let missing: NoteID = replica.captures.ids.make()
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [],
            deletions: [receipt.noteID, missing].map {
                SyncRemoteDeletion(key: SyncRecordKey(.note, $0.description), serverDate: replica.captures.at(5))
            }, fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let clocks = try await replica.db.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT record_id, deleted_at FROM sync_delete_clock").map {
                ($0["record_id"] as String, $0["deleted_at"] as Double)
            }
        }
        #expect(clocks.count == 1)
        #expect(clocks.first?.0 == receipt.noteID.description)
        #expect(clocks.first?.1 == old.timeIntervalSinceReferenceDate)
    }

    @Test func restoredInstallationClearsOldClocksAndCanAgeTheSameDeleteAgain() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let root = folders.make()
        let replica = try await Replica(in: root, installIdentity: StoreInstallIdentity(id: UUID()))
        let receipt = try await replica.record()
        _ = try await replica.notes.delete(.note(receipt.noteID))
        let deleted = try #require(await replica.notes.note(receipt.noteID)?.note)
        let before = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 2)], fetch: before, generation: replica.generation)
        try replica.db.close()
        let db = try StoreDatabase.open(
            locations: .testing(root: root), role: .app, clock: replica.captures.clock,
            installIdentity: StoreInstallIdentity(id: UUID()))
        let notes = NoteRepository(database: db)
        let sync = SyncRepository(notes: notes)
        #expect(db.didRotateDeviceID)
        #expect(
            try await db.pool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_delete_clock") } == 0)

        let zone = UUID()
        var generation = try await sync.transitionAccount(
            "synthetic-first", environment: .development, generation: sync.beginRun())
        generation = try await sync.observeZone(zone, generation: generation)
        try await sync.answer(.restoredStore, .upload, generation: generation)
        let fetch = try await sync.beginFetch(fullInventory: false, generation: generation)
        _ = try await sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 3)], fetch: fetch, generation: generation)
        _ = try await sync.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        #expect(
            try await db.pool.read { db in
                try String.fetchOne(db, sql: "SELECT zone_identity FROM sync_delete_clock")
            } == zone.uuidString)
        replica.captures.clock.advance(by: 40 * 86_400)
        _ = try await notes.purge(before: replica.captures.clock.now())
        #expect(try await notes.note(receipt.noteID) != nil)
    }

    @Test func confirmingTheSameDeleteRebindsItsClockToTheReplacementZone() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        _ = try await replica.notes.delete(.note(receipt.noteID))
        let note = try #require(await replica.notes.note(receipt.noteID)?.note)
        let first = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(note), minute: 2)], fetch: first, generation: replica.generation)
        let replacement = UUID()
        let generation = try await replica.sync.observeZone(replacement, generation: replica.generation)
        try await replica.sync.answer(.zoneRemoved(.deleted), .upload, generation: generation)
        let next = try await replica.sync.beginFetch(fullInventory: false, generation: generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(note), minute: 3)], fetch: next, generation: generation)
        #expect(
            try await replica.db.pool.read { db in
                try String.fetchOne(db, sql: "SELECT zone_identity FROM sync_delete_clock")
            } == replacement.uuidString)
    }

    @Test(arguments: [false, true])
    func anOlderHardDeleteCannotHideANewerOrphanedMoveOrItsEdit(withEdit: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let source: NoteID = replica.captures.ids.make()
        let target: NoteID = replica.captures.ids.make()
        let original = try replica.segment(in: source)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        var moved = original
        moved.noteID = target
        moved.noteGeneration = 1
        var edited = original
        try edited.replaceText("New synthetic human edit", origin: .edited)
        var records = [
            replica.incoming(.note(Note(id: source, createdAt: Captures.base))),
            replica.incoming(.segment(original, assetUpload: nil), minute: 1),
            replica.incoming(.segment(moved, assetUpload: nil), minute: 3),
        ]
        if withEdit { records.append(replica.incoming(.segment(edited, assetUpload: nil), minute: 4, revision: 4)) }
        for record in records {
            _ = try await replica.sync.applyFetchedBatch([record], fetch: fetch, generation: replica.generation)
        }
        let key = SyncRecordKey(.segment, original.id.description)
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: [SyncRemoteDeletion(key: key, serverDate: replica.captures.at(2))],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(Note(id: target, createdAt: Captures.base)), minute: 5)],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let result = try #require(await replica.notes.segment(original.id)?.segment)
        #expect(result.noteID == target)
        #expect(result.noteGeneration == 1)
        #expect(result.text == (withEdit ? edited.text : original.text))
        #expect(result.textOrigin == (withEdit ? .edited : original.textOrigin))
        #expect(result.deletedAt == nil)
        if withEdit {
            let send = try await replica.sync.beginSend(generation: replica.generation)
            let queued = try await replica.pending(send).first { $0.key == key }
            #expect(queued?.systemFields == Data([4]))
        }
    }

    @Test func aChildInTheNextFetchDoesNotDisappearInsideAHardDeletedParent() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let parent: NoteID = replica.captures.ids.make()
        let note = Note(id: parent, createdAt: Captures.base)
        let first = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(note))], fetch: first, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [],
            deletions: [
                SyncRemoteDeletion(key: SyncRecordKey(.note, parent.description), serverDate: replica.captures.at(3))
            ],
            fetch: first, generation: replica.generation)
        _ = try await replica.sync.settleFetch(first, everyZoneSucceeded: true, generation: replica.generation)
        let later = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        let child = try replica.segment(in: parent)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.segment(child, assetUpload: nil), minute: 4)],
            fetch: later, generation: replica.generation)
        _ = try await replica.sync.settleFetch(later, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.segment(child.id)?.segment.noteID == .successor(ofDeleted: parent))
    }

    @Test(arguments: [false, true])
    func consentRequeueKeepsNewCapturesWhileInventoryDropsPurgedRecords(edited: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        let id = try #require(receipt.segmentIDs.first)
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(send), send: send)
        if edited {
            _ = try await replica.notes.replaceText(
                TextReplacement(segment: id, text: "Genuine unsent edit", origin: .edited, writer: .app))
        }
        let unsent = try await replica.notes.record(replica.captures.typed("New offline capture", from: 2, to: 3))
        let unsentID = try #require(unsent.segmentIDs.first)
        #expect(unsent.noteID == receipt.noteID)
        _ = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        try await replica.sync.saveEngineState(Data([7]), generation: replica.generation)
        let next = try await replica.sync.transitionAccount(
            "synthetic-second", environment: .development, generation: replica.generation)
        let returned = try await replica.sync.transitionAccount(
            "synthetic-first", environment: .development, generation: next)
        #expect(try await replica.sync.engineState(generation: returned) == nil)
        try await replica.sync.answer(.accountChanged, .upload, generation: returned)
        #expect(try await replica.sync.diagnostics().pending == 3)
        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: returned)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: returned)
        let segment = try #require(await replica.notes.segment(id)?.segment)
        #expect(segment.deletedAt != nil)
        #expect(segment.noteID == receipt.noteID)
        let successor = NoteID.successor(ofDeleted: receipt.noteID)
        let kept = try #require(await replica.notes.segment(unsentID)?.segment)
        #expect(kept.deletedAt == nil)
        #expect(kept.noteID == successor)
        #expect(try await replica.notes.note(receipt.noteID)?.note.deletedAt != nil)
        #expect(try await replica.sync.diagnostics().pending == 2)
    }

    @Test(arguments: [
        SyncQuestion.restoredStore, .accountChanged, .environmentChanged,
        .zoneRemoved(.purged), .zoneRemoved(.encryptedDataReset), .zoneRemoved(.deleted),
    ])
    func observingAZonePreservesTheExistingConsentQuestion(question: SyncQuestion) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        try await replica.sync.setQuestion(question, generation: replica.generation)
        let upgrades = question == .zoneRemoved(.deleted)
        let lost = try await replica.sync.observeZone(
            nil, loss: upgrades ? .purged : .deleted, generation: replica.generation)
        _ = try await replica.sync.observeZone(UUID(), loss: .deleted, generation: lost)
        let expected: SyncQuestion = upgrades ? .zoneRemoved(.purged) : question
        #expect(try await replica.sync.question() == expected)
    }
}

extension SyncStoreTests {
    @Test(arguments: [(false, false), (true, false), (false, true), (true, true)])
    func verifiedAbsenceAfterAHeldSoftDeleteSettlesEvenWithALocalEdit(acknowledged: Bool, edited: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let records = try await replica.pending(send)
        try await replica.acknowledge(records.filter { acknowledged || $0.key.kind != .note }, send: send)

        var deleted = try #require(await replica.notes.note(receipt.noteID)?.note)
        deleted.deletedAt = replica.captures.at(2)
        try deleted.setTitle("Remote title on held delete", origin: .user, at: replica.captures.at(2))
        let interrupted = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 3)], fetch: interrupted, generation: replica.generation)
        #expect(try await replica.notes.note(receipt.noteID)?.note.deletedAt == nil)
        if edited {
            _ = try await replica.notes.setTitle("Genuine unsent title", of: receipt.noteID, ifRevision: nil)
        }

        let pending = try await pendingAfterInterruptedFetch(replica)
        #expect(try await replica.notes.note(receipt.noteID)?.note.deletedAt != nil)
        #expect(pending.isEmpty)
    }

    @Test func heldSoftDeleteReconcilesATitleNewerThanTheAcknowledgement() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        let id = receipt.noteID
        let key = SyncRecordKey(.note, id.description)
        _ = try await replica.notes.setTitle("Acknowledged title", of: id, ifRevision: nil)
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(send), send: send)

        replica.captures.clock.advance(by: 60)
        _ = try await replica.notes.setTitle("Revised title", of: id, ifRevision: nil)
        var deleted = try #require(await replica.notes.note(id)?.note)
        deleted.deletedAt = replica.captures.at(2)
        let interrupted = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 3)], fetch: interrupted, generation: replica.generation)
        #expect(try await replica.notes.note(id)?.note.deletedAt == nil)

        let pending = try await pendingAfterInterruptedFetch(replica)
        #expect(try await replica.notes.note(id)?.note.deletedAt != nil)
        #expect(!pending.contains { $0.key == key && $0.value != nil })
    }

    @Test func heldSoftDeleteReconcilesARestoredNoteAfterAHardDelete() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let id: NoteID = replica.captures.ids.make()
        let key = SyncRecordKey(.note, id.description)
        let first = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(Note(id: id, createdAt: Captures.base)))],
            deletions: [SyncRemoteDeletion(key: key, serverDate: replica.captures.at(1))],
            fetch: first, generation: replica.generation)
        _ = try await replica.sync.settleFetch(first, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.note(id)?.note.deletedAt != nil)
        _ = try await replica.notes.restore(.note(id))

        var deleted = try #require(await replica.notes.note(id)?.note)
        deleted.deletedAt = replica.captures.at(2)
        let interrupted = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 3)], fetch: interrupted, generation: replica.generation)
        #expect(try await replica.notes.note(id)?.note.deletedAt == nil)

        let pending = try await pendingAfterInterruptedFetch(replica)
        #expect(try await replica.notes.note(id)?.note.deletedAt != nil)
        #expect(!pending.contains { $0.key == key && $0.value != nil })
    }

    private func pendingAfterInterruptedFetch(_ replica: Replica) async throws -> [SyncPendingRecord] {
        let other = try await replica.sync.transitionAccount(
            "synthetic-second", environment: .development, generation: replica.generation)
        let returned = try await replica.sync.transitionAccount(
            "synthetic-first", environment: .development, generation: other)
        try await replica.sync.answer(.accountChanged, .upload, generation: returned)
        let inventory = try await replica.sync.beginFetch(fullInventory: true, generation: returned)
        _ = try await replica.sync.settleFetch(inventory, everyZoneSucceeded: true, generation: returned)

        let next = try await replica.sync.beginSend(generation: returned)
        return try await replica.sync.nextPendingRecords(send: next, generation: returned) { _ in
            .include(fieldBytes: 100)
        }
    }

    @Test func decliningLargeSoftDeleteKeepsFirstReceivedRecordFields() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipts = try await [replica.record(), replica.record(5)]
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        var deletions: [SyncFetchedRecord] = []
        for (index, receipt) in receipts.enumerated() {
            var note = try #require(await replica.notes.note(receipt.noteID)?.note)
            note.deletedAt = replica.captures.at(8)
            deletions.append(
                SyncFetchedRecord(
                    value: .note(note), systemFields: Data([UInt8(index), 4]), opaqueFields: Data([UInt8(index), 5]),
                    serverDate: replica.captures.at(9)))
        }
        _ = try await replica.sync.applyFetchedBatch(deletions, fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        #expect(
            try await replica.db.pool.read { db in
                try Int.fetchOne(
                    db,
                    sql: """
                        SELECT COUNT(*) FROM sync_record WHERE record_type = 'note'
                        AND synced_digest IS NULL AND synced_deleted_at IS NULL AND server_modified_at IS NOT NULL
                        """)
            } == 2)
        try await replica.sync.answer(question, .upload, generation: replica.generation)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        for deletion in deletions {
            let offered = try #require(pending.first(where: { $0.key == deletion.value.key }))
            let value = try #require(offered.value)
            #expect(value.deletedAt == nil)
            #expect(offered.systemFields == deletion.systemFields)
            #expect(offered.opaqueFields == deletion.opaqueFields)
        }
    }

    @Test func settlingASoftDeleteDoesNotRecreateALocallyPurgedNote() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        var deleted = try #require(await replica.notes.note(receipt.noteID)?.note)
        deleted.deletedAt = replica.captures.at(2)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 3)], fetch: fetch, generation: replica.generation)
        #expect(try await replica.notes.note(receipt.noteID)?.note.deletedAt == nil)
        _ = try await replica.notes.delete(.note(receipt.noteID))
        replica.captures.clock.advance(by: 40 * 86_400)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.note(receipt.noteID) == nil)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.note(receipt.noteID) == nil)
    }

    @Test func settlingAnOrphanDoesNotRecreateALocallyPurgedSegment() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        let id = try #require(receipt.segmentIDs.first)
        let target: NoteID = replica.captures.ids.make()
        var moved = try #require(await replica.notes.segment(id)?.segment)
        moved.noteID = target
        moved.noteGeneration += 1
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.segment(moved, assetUpload: nil), minute: 3)],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.notes.delete(.segment(id))
        replica.captures.clock.advance(by: 40 * 86_400)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.segment(id) == nil)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(Note(id: target, createdAt: Captures.base)), minute: 4)],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.segment(id) == nil)
        #expect(
            try await replica.db.pool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_orphan") } == 0)
    }

    @Test func inventoryDoesNotResetAnExplicitDeletionClock() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let id: NoteID = replica.captures.ids.make()
        let initial = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(Note(id: id, createdAt: Captures.base)))], fetch: initial,
            generation: replica.generation)
        _ = try await replica.sync.settleFetch(initial, everyZoneSucceeded: true, generation: replica.generation)
        let inventory = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        let date = replica.captures.at(1)
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: [SyncRemoteDeletion(key: SyncRecordKey(.note, id.description), serverDate: date)],
            fetch: inventory, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.setting(.appendWindow, value: "11"), minute: 40 * 24 * 60)],
            fetch: inventory, generation: replica.generation)
        _ = try await replica.sync.settleFetch(inventory, everyZoneSucceeded: true, generation: replica.generation)
        #expect(
            try await replica.db.pool.read { db in
                try Double.fetchOne(db, sql: "SELECT server_date FROM sync_delete_clock")
            } == date.timeIntervalSinceReferenceDate)
        replica.captures.clock.advance(by: 41 * 86_400)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.note(id) == nil)
    }

    @Test func restartedInventoryUpgradesAHeldSoftDeletionAndKeepsItsDates() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let id: NoteID = replica.captures.ids.make()
        var note = Note(id: id, createdAt: Captures.base)
        let inventory = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(note))], fetch: inventory, generation: replica.generation)
        let deletedAt = replica.captures.at(2)
        let serverDate = replica.captures.at(3)
        note.deletedAt = deletedAt
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(note), minute: 3)], fetch: inventory, generation: replica.generation)
        let restarted = try await replica.sync.beginFetch(
            fullInventory: true, restartInventory: true, generation: replica.generation)
        #expect(restarted == inventory)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.setting(.appendWindow, value: "11"), minute: 40 * 24 * 60)],
            fetch: restarted, generation: replica.generation)
        _ = try await replica.sync.settleFetch(restarted, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.note(id)?.note.deletedAt == deletedAt)
        #expect(
            try await replica.db.pool.read { db in
                try Bool.fetchOne(db, sql: "SELECT remote_deleted FROM sync_record WHERE record_type = 'note'")
            } == true)
        #expect(
            try await replica.db.pool.read { db in
                try Double.fetchOne(db, sql: "SELECT server_date FROM sync_delete_clock")
            } == serverDate.timeIntervalSinceReferenceDate)
    }

    @Test func aFetchedLaterSoftDeleteProtectsTheEarlierLocalDelete() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        _ = try await replica.notes.delete(.note(receipt.noteID))
        var remote = try #require(await replica.notes.note(receipt.noteID)?.note)
        let localDate = remote.deletedAt
        remote.deletedAt = replica.captures.at(2)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(remote), minute: 3)], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        replica.captures.clock.advance(by: 40 * 86_400)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        let note = try #require(await replica.notes.note(receipt.noteID)?.note)
        #expect(note.deletedAt == localDate)
    }

    @Test func aChildCanJoinALocallyRestoredParentBeforeItsUpload() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let parent: NoteID = replica.captures.ids.make()
        let first = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(Note(id: parent, createdAt: Captures.base)))],
            fetch: first, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [],
            deletions: [
                SyncRemoteDeletion(key: SyncRecordKey(.note, parent.description), serverDate: replica.captures.at(2))
            ],
            fetch: first, generation: replica.generation)
        _ = try await replica.sync.settleFetch(first, everyZoneSucceeded: true, generation: replica.generation)
        _ = try await replica.notes.restore(.note(parent))
        let child = try replica.segment(in: parent)
        let later = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.segment(child, assetUpload: nil), minute: 3)],
            fetch: later, generation: replica.generation)
        _ = try await replica.sync.settleFetch(later, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.segment(child.id)?.segment.noteID == parent)
    }
}
