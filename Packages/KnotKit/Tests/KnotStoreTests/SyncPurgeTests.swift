import Foundation
import GRDB
import KnotCore
import KnotTestSupport
import Testing

@testable import KnotStore

extension SyncStoreTests {
    @Test(arguments: [false, true])
    func inventoryDropsAnOfflineCloseAndKeepsTheNewNote(withTitleEdit: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let old = try await replica.record()
        try await acknowledgeLocalRecords(replica)
        let fresh = try await replica.record(2)
        let oldNote = try #require(await replica.notes.note(old.noteID)?.note)
        #expect(oldNote.closedAt != nil)
        if withTitleEdit {
            _ = try await replica.notes.setTitle("Offline title", of: old.noteID, ifRevision: nil)
        }
        let noteKey = SyncRecordKey(.note, old.noteID.description)

        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: false, generation: replica.generation)
        #expect(try await replica.notes.note(old.noteID)?.note.deletedAt == nil)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)

        #expect(try await replica.notes.note(old.noteID)?.note.deletedAt != nil)
        try await expectPurged(noteKey, on: replica)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        #expect(
            Set(pending.map(\.key))
                == Set(
                    [SyncRecordKey(.note, fresh.noteID.description)]
                        + fresh.segmentIDs.map {
                            SyncRecordKey(.segment, $0.description)
                        }))
        try await replica.acknowledge(pending, send: send)
        #expect(try await replica.sync.diagnostics().pending == 0)
        #expect(try await replica.notes.stream(after: nil, limit: 10).notes.map(\.note.id) == [fresh.noteID])
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func purgeWinsOverAnOfflineMove(inventory: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let source = try await replica.record()
        let segment = try #require(source.segmentIDs.first)
        let other = try await replica.notes.record(replica.captures.typed("Synthetic second segment", from: 2, to: 3))
        let otherID = try #require(other.segmentIDs.first)
        #expect(other.noteID == source.noteID)
        try await acknowledgeLocalRecords(replica)

        let move = try await replica.notes.move(segment, from: source.noteID)
        guard case .moved(let result) = move else {
            Issue.record("The offline move did not occur.")
            return
        }
        let target = result.to.note.id
        let purged = [
            SyncRecordKey(.note, source.noteID.description),
            SyncRecordKey(.segment, segment.description),
            SyncRecordKey(.segment, otherID.description),
        ]
        let fetch = try await replica.sync.beginFetch(fullInventory: inventory, generation: replica.generation)
        if !inventory {
            _ = try await replica.sync.applyFetchedBatch(
                [], deletions: purged.map { SyncRemoteDeletion(key: $0, serverDate: replica.captures.at(45_000)) },
                fetch: fetch, generation: replica.generation)
        }
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)

        for key in purged { try await expectPurged(key, on: replica) }
        #expect(try await replica.notes.segment(segment)?.segment.deletedAt != nil)
        #expect(try await replica.notes.note(target)?.note.deletedAt == nil)
        #expect(try await replica.notes.stream(after: nil, limit: 10).notes.isEmpty)
        #expect(try await replica.sync.diagnostics().pending == 0)
        expectConsistent(replica.db)
    }

    @Test func unknownItemRequiresSameZoneInventoryForAnAcknowledgedEdit() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let original = try await replica.record()
        try await acknowledgeLocalRecords(replica)
        _ = try await replica.notes.setTitle("Offline title", of: original.noteID, ifRevision: nil)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        let record = try #require(pending.first)
        #expect(record.systemFields != nil)
        let outcome = [SyncSentRecord(record, outcome: .unknownItem)]
        let stale = SyncGeneration(run: replica.generation.run - 1, account: replica.generation.account)
        await expectFailure(.cancelled) {
            try await replica.sync.recordSentBatch(outcome, send: send, generation: stale)
        }
        #expect(try await !replica.sync.needsInventory(at: Captures.base, generation: replica.generation))
        try await replica.sync.recordSentBatch(outcome, send: send, generation: replica.generation)
        #expect(try await replica.sync.needsInventory(at: Captures.base, generation: replica.generation))
        #expect(try await replica.sync.diagnostics().pending == 1)
        try await replica.fetchReady()
        #expect(try await replica.sync.needsInventory(at: Captures.base, generation: replica.generation))
        let retry = try await replica.sync.beginSend(generation: replica.generation)
        #expect(try await replica.pending(retry).isEmpty)

        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        try await expectPurged(record.key, on: replica)
        #expect(try await replica.sync.diagnostics().pending == 0)
        #expect(try await !replica.sync.needsInventory(at: Captures.base, generation: replica.generation))
    }

    @Test func unknownItemClearsAnArchivedSettingTagForTheNextSend() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.setting(.appendWindow, value: "10"))], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        try await setWindow(try AppendWindow(minutes: 12), in: replica.db)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        let record = try #require(pending.first)
        #expect(record.systemFields != nil)

        try await replica.sync.recordSentBatch(
            [SyncSentRecord(record, outcome: .unknownItem)], send: send, generation: replica.generation)
        let retry = try await replica.sync.beginSend(generation: replica.generation)
        let waiting = try await replica.pending(retry)
        #expect(waiting.first?.systemFields == nil)
        #expect(waiting.first?.value == record.value)
        try await replica.acknowledge(waiting, send: retry)
        #expect(try await replica.sync.diagnostics().pending == 0)
    }

    private func acknowledgeLocalRecords(_ replica: Replica) async throws {
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(send), send: send)
        #expect(try await replica.sync.diagnostics().pending == 0)
    }

    private func expectPurged(_ key: SyncRecordKey, on replica: Replica) async throws {
        let (deleted, fields) = try await replica.db.pool.read { db in
            let row = try Row.fetchOne(
                db,
                sql: "SELECT remote_deleted, system_fields FROM sync_record WHERE record_type = ? AND record_id = ?",
                arguments: [key.kind.rawValue, key.id])
            return (row?["remote_deleted"] as Bool?, row?["system_fields"] as Data?)
        }
        #expect(deleted == true)
        #expect(fields == nil)
    }
}
