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
        if inventory {
            try await advanceServerAndPurge(replica)
            #expect(try await replica.notes.note(target) == nil)
            let freshMinute = 32.0 * 24 * 60 + 10
            let fresh = try await replica.record(freshMinute)
            let send = try await replica.sync.beginSend(generation: replica.generation)
            let pending = try await replica.pending(send)
            let deletes = pending.filter { $0.value == nil }
            #expect(deletes.contains { $0.key == SyncRecordKey(.note, target.description) && $0.systemFields == nil })
            #expect(pending.filter { $0.value != nil }.count == 2)
            try await replica.sync.recordSentBatch(
                deletes.map { SyncSentRecord($0, outcome: .unknownItem) }, send: send, generation: replica.generation)
            #expect(try await replica.sync.diagnostics().pending == 2)
            try await replica.acknowledge(pending.filter { $0.value != nil }, send: send)
            #expect(try await replica.sync.diagnostics().pending == 0)
            #expect(try await replica.notes.stream(after: nil, limit: 10).notes.map(\.note.id) == [fresh.noteID])
        }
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

    enum ParentDuringSegmentPurge: CaseIterable {
        case live, softDeleted, purged
    }

    @Test(arguments: ParentDuringSegmentPurge.allCases)
    func keptSaveSurvivesAConfirmedPurgeAndLocalCleanup(parent: ParentDuringSegmentPurge) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let capture = replica.captures.typed("Initial synthetic text", from: 0, to: 1)
        let receipt = try await replica.notes.record(capture)
        let original = SegmentID(capture.id)
        let copy = SegmentID.keptSave(of: capture.id)
        try await acknowledgeLocalRecords(replica)
        _ = try await replica.notes.replaceText(
            TextReplacement(segment: original, text: "Offline edit", origin: .edited, writer: .app))
        replica.captures.clock.set(replica.captures.at(2))
        _ = try await replica.notes.end(
            CaptureEnd(
                captureID: capture.id, endedAt: replica.captures.at(2),
                outcome: .stored(.text("Synthetic late save")), revision: 2))
        #expect(try await replica.notes.segment(copy)?.segment.conflictOf == original)

        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        if parent != .purged {
            var note = try #require(await replica.notes.note(receipt.noteID)?.note)
            if parent == .softDeleted { note.deletedAt = replica.captures.at(2) }
            _ = try await replica.sync.applyFetchedBatch(
                [replica.incoming(.note(note), minute: 3)], fetch: fetch, generation: replica.generation)
        }
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let target = parent == .live ? receipt.noteID : NoteID.successor(ofDeleted: receipt.noteID)
        let kept = try #require(await replica.notes.segment(copy)?.segment)
        #expect(kept.noteID == target)
        #expect(kept.conflictOf == nil)
        #expect(kept.deletedAt == nil)
        let continuation = SegmentID.keptSave(of: capture.id, position: 1)
        let grown = String(repeating: "Synthetic continuation ", count: Limits.segmentTextBytes / 20)
        let pieces = TextPieces.split(grown)
        try #require(pieces.count == 2)
        replica.captures.clock.set(replica.captures.at(4))
        _ = try await replica.notes.end(
            CaptureEnd(
                captureID: capture.id, endedAt: replica.captures.at(4), outcome: .stored(.text(grown)),
                revision: 3))
        let second = try #require(await replica.notes.segment(continuation)?.segment)
        #expect(second.noteID == target)
        #expect(second.noteGeneration == kept.noteGeneration)
        #expect(second.conflictOf == nil)
        #expect(second.pieceOf == copy)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let queued = try await replica.pending(send)
        #expect(queued.contains { $0.key == SyncRecordKey(.segment, copy.description) && $0.value != nil })

        try await advanceServerAndPurge(replica)
        #expect(try await replica.notes.segment(original) == nil)
        if parent != .live { #expect(try await replica.notes.note(receipt.noteID) == nil) }
        #expect(try await replica.notes.segment(copy)?.segment.text == pieces[0])
        #expect(try await replica.notes.segment(continuation)?.segment.text == pieces[1])
        #expect(try await replica.notes.segment(continuation)?.segment.noteID == target)
        #expect(try await replica.notes.stream(after: nil, limit: 10).notes.map(\.note.id) == [target])
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func unrelatedLargeDeleteConsentCannotReopenSendingDuringUnknownItemRecovery(includesDeletedSetting: Bool)
        async throws
    {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let first = try await replica.record()
        let second = try await replica.record(2)
        let third = try await replica.record(4)
        try await acknowledgeLocalRecords(replica)
        let setting = SyncValue.setting(.appendWindow, value: "10")
        if includesDeletedSetting {
            let fetched = SyncFetchedRecord(value: setting, systemFields: Data([12]), serverDate: Captures.base)
            try await fetchKnownRecords([fetched], sync: replica.sync, generation: replica.generation)
        }
        _ = try await replica.notes.setTitle("Pending offline title", of: third.noteID, ifRevision: nil)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let record = try #require(await replica.pending(send).first)
        #expect(record.key == SyncRecordKey(.note, third.noteID.description))
        try await replica.sync.recordSentBatch(
            [SyncSentRecord(record, outcome: .unknownItem)], send: send, generation: replica.generation)

        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        var deletions = [first, second].map {
            SyncRemoteDeletion(
                key: SyncRecordKey(.note, $0.noteID.description), serverDate: replica.captures.at(5))
        }
        if includesDeletedSetting {
            deletions.append(SyncRemoteDeletion(key: setting.key, serverDate: replica.captures.at(5)))
        }
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: deletions, fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 3)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        let replay = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: [deletions[0]], fetch: replay, generation: replica.generation)
        _ = try await replica.sync.settleFetch(replay, everyZoneSucceeded: true, generation: replica.generation)
        let kept = try #require(await replica.notes.note(first.noteID))
        #expect(kept.note.deletedAt == nil)
        #expect(try await replica.sync.needsInventory(at: Captures.base, generation: replica.generation))
        let retry = try await replica.sync.beginSend(generation: replica.generation)
        #expect(try await replica.pending(retry).isEmpty)
        let inventory = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.settleFetch(
            inventory, everyZoneSucceeded: true, largeDeleteShare: 1, generation: replica.generation)
        try await expectPurged(record.key, on: replica)
        if includesDeletedSetting {
            let send = try await replica.sync.beginSend(generation: replica.generation)
            let pending = try await replica.pending(send)
            let offered = try #require(pending.first { $0.key == setting.key })
            #expect(offered.value == setting)
            #expect(offered.systemFields == nil)
            #expect(pending.count == 1)
        } else {
            #expect(try await replica.sync.diagnostics().pending == 0)
        }
    }

    @Test(arguments: [false, true])
    func declinedDeletionSurvivesAMissingInitialAckOrAnEqualReplacementAck(replacementAcknowledged: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try await replica.record()
        let second = try await replica.record(2)
        _ = try await replica.record(4)
        if replacementAcknowledged {
            try await acknowledgeLocalRecords(replica)
        } else {
            try await replica.fetchReady()
            let send = try await replica.sync.beginSend(generation: replica.generation)
            let offered = try await replica.pending(send)
            #expect(offered.contains { $0.key == SyncRecordKey(.note, first.noteID.description) })
        }

        let date = replica.captures.at(5)
        let deletions = [first, second].map {
            SyncRemoteDeletion(key: SyncRecordKey(.note, $0.noteID.description), serverDate: date)
        }
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: deletions, fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 3)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        let key = deletions[0].key
        if replacementAcknowledged {
            let send = try await replica.sync.beginSend(generation: replica.generation)
            let offered = try await replica.pending(send)
            let replacement = try #require(offered.first { $0.key == key })
            try await replica.sync.recordSentBatch(
                [SyncSentRecord(replacement, outcome: .saved(systemFields: Data([2]), serverDate: date))],
                send: send, generation: replica.generation)
            #expect(
                try await replica.db.pool.read { db in
                    try Bool.fetchOne(
                        db,
                        sql: """
                            SELECT keep_local_at IS NULL AND declined_delete_at = ? FROM sync_record
                            WHERE record_type = 'note' AND record_id = ?
                            """, arguments: [date.stored, key.id])
                } == true)
        }

        let replay = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: [deletions[0]], fetch: replay, generation: replica.generation)
        _ = try await replica.sync.settleFetch(replay, everyZoneSucceeded: true, generation: replica.generation)
        let kept = try #require(await replica.notes.note(first.noteID))
        #expect(kept.note.deletedAt == nil)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let offered = try await replica.pending(send)
        #expect(offered.contains { $0.key == key } == !replacementAcknowledged)
        expectConsistent(replica.db)
    }

    @Test func unknownItemAcknowledgesADeleteQueuedByCleanupOfAServerPurgedRecord() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let original = try await replica.record()
        let segment = try #require(original.segmentIDs.first)
        try await acknowledgeLocalRecords(replica)
        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.sync.diagnostics().pending == 0)

        try await advanceServerAndPurge(replica)
        #expect(try await replica.notes.note(original.noteID) == nil)
        #expect(try await replica.notes.segment(segment) == nil)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let deletes = try await replica.pending(send)
        #expect(deletes.count == 2)
        #expect(deletes.allSatisfy { $0.value == nil && $0.systemFields == nil })
        try await replica.sync.recordSentBatch(
            deletes.map { SyncSentRecord($0, outcome: .unknownItem) }, send: send, generation: replica.generation)
        #expect(try await replica.sync.diagnostics().pending == 0)
        expectConsistent(replica.db)
    }

    enum ZoneAfterUnknownItem: CaseIterable {
        case sameEmpty, sameOlderSetting, replacement
    }

    @Test(arguments: ZoneAfterUnknownItem.allCases)
    func inventoryRecoveryBindsToTheObservedSentinel(destination: ZoneAfterUnknownItem) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let original = try await replica.record()
        try await replica.fetchReady()
        let initialSend = try await replica.sync.beginSend(generation: replica.generation)
        let sent = try await replica.pending(initialSend)
        try await replica.sync.recordSentBatch(
            sent.map {
                SyncSentRecord($0, outcome: .saved(systemFields: Data([10]), serverDate: replica.captures.at(10)))
            },
            send: initialSend, generation: replica.generation)
        _ = try await replica.notes.setTitle("Offline title", of: original.noteID, ifRevision: nil)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try #require(await replica.pending(send).first)
        try await replica.sync.recordSentBatch(
            [SyncSentRecord(pending, outcome: .unknownItem)], send: send, generation: replica.generation)
        var generation = try await replica.sync.observeZone(nil, generation: replica.generation)
        let replacement = destination == .replacement
        generation = try await replica.sync.observeZone(replacement ? UUID() : replica.zone, generation: generation)
        try await replica.sync.answer(.zoneRemoved(.deleted), .upload, generation: generation)
        let delta = try await replica.sync.beginFetch(fullInventory: false, generation: generation)
        _ = try await replica.sync.settleFetch(delta, everyZoneSucceeded: true, generation: generation)
        #expect(try await replica.sync.needsInventory(at: Captures.base, generation: generation) == !replacement)
        let retry = try await replica.sync.beginSend(generation: generation)
        let waiting = try await replica.sync.nextPendingRecords(send: retry, generation: generation) { _ in
            .include(fieldBytes: 100)
        }
        if replacement {
            #expect(waiting.count == 2)
            #expect(waiting.allSatisfy { $0.value != nil && $0.systemFields == nil })
            return
        }
        #expect(waiting.isEmpty)
        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: generation)
        if destination == .sameOlderSetting {
            _ = try await replica.sync.applyFetchedBatch(
                [replica.incoming(.setting(.appendWindow, value: "11"), minute: 1)],
                fetch: fetch, generation: generation)
        }
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        try await expectPurged(SyncRecordKey(.note, original.noteID.description), on: replica)
        #expect(try await replica.sync.diagnostics().pending == 0)
        #expect(try await !replica.sync.needsInventory(at: Captures.base, generation: generation))
    }

    private func advanceServerAndPurge(_ replica: Replica) async throws {
        replica.captures.clock.advance(by: 32 * 86_400)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.setting(.appendWindow, value: "11"), minute: 32 * 24 * 60)],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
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
