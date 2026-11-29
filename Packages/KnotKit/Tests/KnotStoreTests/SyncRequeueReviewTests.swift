import Foundation
import GRDB
import KnotCore
import KnotTestSupport
import Security
import Testing

@testable import KnotStore

extension SyncStoreTests {
    @Test(arguments: [false, true])
    func expiredConsentAllowsLaterDeletionInContinuingOrRestartedInventory(restart: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let sync = replica.sync
        let generation = replica.generation
        let first = try makeReviewPair(in: replica)
        let second = try makeReviewPair(in: replica)
        try await fetchKnownRecords(first + second, sync: sync, generation: generation)
        try await fetchReviewDeletes([first[0], second[0]], in: replica, minute: 5)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await sync.question() == question)
        try await sync.answer(question, .upload, generation: generation)

        replica.captures.clock.advance(by: 30 * 86_400)
        let firstSoft = try reviewSoftDelete(first[0], in: replica, minute: 3)
        let secondSoft = try reviewSoftDelete(second[0], in: replica, minute: 3)
        var fetch = try await sync.beginFetch(fullInventory: true, generation: generation)
        _ = try await sync.applyFetchedBatch([firstSoft], fetch: fetch, generation: generation)
        var records = [secondSoft, first[1], second[1]]
        var deletions: [SyncRemoteDeletion] = []
        let newFields = Data([77])
        if restart {
            fetch = try await sync.beginFetch(fullInventory: true, restartInventory: true, generation: generation)
            let later = try reviewSoftDelete(first[0], in: replica, minute: 4)
            records.append(
                SyncFetchedRecord(
                    value: later.value, systemFields: later.systemFields, opaqueFields: newFields,
                    serverDate: later.serverDate))
        } else {
            deletions.append(SyncRemoteDeletion(key: first[0].value.key, serverDate: replica.captures.at(5)))
        }
        _ = try await sync.applyFetchedBatch(records, deletions: deletions, fetch: fetch, generation: generation)
        _ = try await sync.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        #expect(try await sync.question() == question)
        try await sync.answer(question, .upload, generation: generation)

        let pending = try await reviewPending(in: replica, generation: generation)
        let offered = try #require(pending.first { $0.key == first[0].value.key })
        let value = try #require(offered.value)
        #expect(value.deletedAt == nil)
        #expect(offered.systemFields == (restart ? Data([4]) : nil))
        #expect(offered.opaqueFields == (restart ? newFields : first[0].opaqueFields))
        expectConsistent(replica.db)
    }

    @Test func renewingConsentForAnOlderSoftDeleteRetainsTheLaterHardDeleteDate() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try makeReviewPair(in: replica)
        let second = try makeReviewPair(in: replica)
        try await fetchKnownRecords(first + second, sync: replica.sync, generation: replica.generation)
        try await fetchReviewDeletes([first[0], second[0]], in: replica, minute: 5)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        replica.captures.clock.advance(by: 30 * 86_400)
        let older = try [first[0], second[0]].map { try reviewSoftDelete($0, in: replica, minute: 3) }
        try await fetchKnownRecords(
            older + [first[1], second[1]], inventory: true, sync: replica.sync, generation: replica.generation)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        try await fetchReviewDeletes([first[0]], in: replica, minute: 5)
        let pending = try await reviewPending(in: replica, generation: replica.generation)
        let offered = try #require(pending.first { $0.key == first[0].value.key })
        let value = try #require(offered.value)
        #expect(value.deletedAt == nil)
        expectConsistent(replica.db)
    }

    @Test func keepingLocalAfterInventoryProtectsFieldsFromEqualDateReplay() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try makeReviewPair(in: replica)
        let second = try makeReviewPair(in: replica)
        try await fetchKnownRecords(first + second, sync: replica.sync, generation: replica.generation)
        try await fetchKnownRecords([], inventory: true, sync: replica.sync, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        let original = first[0]
        let replay = SyncFetchedRecord(
            value: original.value, systemFields: original.systemFields, serverDate: original.serverDate)
        try await fetchKnownRecords([replay], inventory: true, sync: replica.sync, generation: replica.generation)
        let pending = try await reviewPending(in: replica, generation: replica.generation)
        let offered = try #require(pending.first { $0.key == original.value.key })
        let retained = try #require(original.opaqueFields)
        #expect(offered.opaqueFields == retained)
        expectConsistent(replica.db)
    }

    @Test func keepingRestoredNoteClearsTagFromSoftDeleteFollowedByHardDelete() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try makeReviewPair(in: replica)
        let second = try makeReviewPair(in: replica)
        try await fetchKnownRecords(first + second, sync: replica.sync, generation: replica.generation)
        try await fetchReviewDeletes([first[0]], in: replica, minute: 1)
        guard case .note(let note) = first[0].value else { throw KnotError.unexpected }
        _ = try await replica.notes.restore(.note(note.id))

        let soft = try reviewSoftDelete(first[0], in: replica, minute: 4)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch([soft], fetch: fetch, generation: replica.generation)
        let deletions = [first[0], second[0]].map {
            SyncRemoteDeletion(key: $0.value.key, serverDate: replica.captures.at(5))
        }
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: deletions, fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        let pending = try await reviewPending(in: replica, generation: replica.generation)
        let offered = try #require(pending.first { $0.key == first[0].value.key })
        let value = try #require(offered.value)
        #expect(value.deletedAt == nil)
        #expect(offered.systemFields == nil)
        expectConsistent(replica.db)
    }

    @Test func decliningHardDeletesIgnoresOlderAndEqualReplaysButAppliesLaterDeletes() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try makeReviewPair(in: replica)
        let second = try makeReviewPair(in: replica)
        try await fetchKnownRecords(first + second, sync: replica.sync, generation: replica.generation)
        try await fetchReviewDeletes(first + second, in: replica, minute: 5)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        for minute in [4.0, 5.0] {
            try await fetchReviewDeletes(first, in: replica, minute: minute)
            let pending = try await reviewPending(in: replica, generation: replica.generation)
            for record in first {
                let offered = try #require(pending.first { $0.key == record.value.key })
                let value = try #require(offered.value)
                #expect(value.deletedAt == nil)
                #expect(offered.opaqueFields == record.opaqueFields)
            }
        }
        try await fetchReviewDeletes(first, in: replica, minute: 6)
        let pending = try await reviewPending(in: replica, generation: replica.generation)
        #expect(first.allSatisfy { record in !pending.contains { $0.key == record.value.key } })
        guard case .note(let note) = first[0].value, case .segment(let segment, _) = first[1].value else {
            throw KnotError.unexpected
        }
        #expect(try await replica.notes.note(note.id)?.note.deletedAt == replica.captures.at(6))
        #expect(try await replica.notes.segment(segment.id)?.segment.deletedAt == replica.captures.at(6))
        expectConsistent(replica.db)
    }

    @Test func aNewerSoftDeleteEndsKeepLocalProtectionAndAllowsPurgeRecovery() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try makeReviewPair(in: replica)
        let second = try makeReviewPair(in: replica)
        try await fetchKnownRecords(first + second, sync: replica.sync, generation: replica.generation)
        let held = try [first[0], second[0]].map { try reviewSoftDelete($0, in: replica, minute: 5) }
        try await fetchKnownRecords(held, sync: replica.sync, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        let newer = try reviewSoftDelete(first[0], in: replica, minute: 6)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch([newer], fetch: fetch, generation: replica.generation)
        let key = newer.value.key
        let keepLocal = try await replica.db.pool.read { db in
            try Bool.fetchOne(
                db,
                sql: "SELECT keep_local_at IS NOT NULL FROM sync_record WHERE record_type = 'note' AND record_id = ?",
                arguments: [key.id])
        }
        #expect(keepLocal == false)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        let offered = try #require(pending.first { $0.key == key })
        #expect(offered.value?.deletedAt == replica.captures.at(6))
        try await replica.sync.recordSentBatch(
            [SyncSentRecord(offered, outcome: .unknownItem)], send: send, generation: replica.generation)
        #expect(try await replica.sync.needsInventory(at: replica.captures.at(6), generation: replica.generation))
        try await fetchKnownRecords([second[1]], inventory: true, sync: replica.sync, generation: replica.generation)
        let afterPurge = try await reviewPending(in: replica, generation: replica.generation)
        #expect(!afterPurge.contains { $0.key == key })
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func keepLocalConsentExpiresAtThirtyDays(softDeletion: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try makeReviewPair(in: replica)
        let second = try makeReviewPair(in: replica)
        try await fetchKnownRecords(first + second, sync: replica.sync, generation: replica.generation)
        let inventoryRecords: [SyncFetchedRecord]
        if softDeletion {
            let deleted = try [first[0], second[0]].map { try reviewSoftDelete($0, in: replica, minute: 5) }
            try await fetchKnownRecords(deleted, sync: replica.sync, generation: replica.generation)
            inventoryRecords = deleted + [first[1], second[1]]
        } else {
            inventoryRecords = []
            try await fetchReviewDeletes(first + second, in: replica, minute: 5)
        }
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)

        replica.captures.clock.advance(by: 30 * 86_400 - 1)
        try await fetchKnownRecords(
            inventoryRecords, inventory: true, sync: replica.sync, generation: replica.generation)
        #expect(try await replica.sync.question() == nil)
        let pending = try await reviewPending(in: replica, generation: replica.generation)
        for record in [first[0], second[0]] {
            let upload = try #require(pending.first { $0.key == record.value.key })
            let value = try #require(upload.value)
            #expect(value.deletedAt == nil)
        }

        replica.captures.clock.advance(by: 1)
        try await fetchKnownRecords(
            inventoryRecords, inventory: true, sync: replica.sync, generation: replica.generation)
        #expect(try await replica.sync.question() == question)
        #expect(try await replica.notes.stream(after: nil, limit: 10).notes.count == 2)
        expectConsistent(replica.db)
    }

    @Test func keepingSoftHeldNotesProtectsAnOmittedNoteUntilSave() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let first = try await replica.record()
        let second = try await replica.record(2)
        let firstNote = try #require(await replica.notes.note(first.noteID))
        let secondNote = try #require(await replica.notes.note(second.noteID))
        let live: [SyncValue] = [.note(firstNote.note), .note(secondNote.note)]
        let fields = Data([11])
        let soft = try live.map { record in
            guard case .note(var note) = record else { throw KnotError.unexpected }
            note.deletedAt = replica.captures.at(4)
            return SyncFetchedRecord(
                value: .note(note), systemFields: Data([2]), opaqueFields: fields, serverDate: replica.captures.at(5))
        }
        try await fetchKnownRecords(soft, sync: replica.sync, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)
        try await fetchKnownRecords([soft[0]], inventory: true, sync: replica.sync, generation: replica.generation)

        let send = try await replica.sync.beginSend(generation: replica.generation)
        let queued = try await replica.pending(send)
        let omitted = try #require(queued.first { $0.key == live[1].key })
        #expect(omitted.value?.deletedAt == nil)
        #expect(omitted.opaqueFields == fields)
        #expect(omitted.systemFields == Data([2]))
        let note = try #require(await replica.notes.note(second.noteID))
        #expect(note.note.deletedAt == nil)
        try await replica.sync.recordSentBatch(
            [SyncSentRecord(omitted, outcome: .unknownItem)], send: send, generation: replica.generation)
        #expect(try await replica.sync.needsInventory(at: Captures.base, generation: replica.generation) == false)
        let retry = try await replica.sync.beginSend(generation: replica.generation)
        let retried = try await replica.pending(retry)
        let offered = try #require(retried.first { $0.key == omitted.key })
        #expect(offered.systemFields == nil)
        #expect(offered.opaqueFields == fields)
        expectConsistent(replica.db)
    }

    @Test func keepingOtherNotesLeavesReplayedTombstonesAsHardDeletes() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let pairs = try (0..<3).map { _ in try makeReviewPair(in: replica) }
        try await fetchKnownRecords(
            pairs.flatMap { $0 }, sync: replica.sync, generation: replica.generation)
        try await fetchReviewDeletes(pairs[0], in: replica, minute: 1)
        try await fetchReviewDeletes(pairs.flatMap { $0 }, in: replica, minute: 2)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: replica.generation)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        for purged in pairs[0] {
            let offered = try #require(pending.first { $0.key == purged.value.key })
            #expect(offered.value == nil)
        }
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func returningInventoryCannotReplaceCarriedFields(replayOmitsFields: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let original = try await fetchKnownFields(in: replica)
        let second = try await enterReviewAccount(in: replica)
        let newer = original.map {
            SyncFetchedRecord(
                value: $0.value, systemFields: Data([2]), opaqueFields: Data([22]), serverDate: replica.captures.at(2))
        }
        try await fetchKnownRecords(newer, sync: replica.sync, generation: second)
        let returned = try await returnToReviewAccount(in: replica, generation: second)
        let replay = original.map {
            SyncFetchedRecord(
                value: $0.value, systemFields: $0.systemFields, opaqueFields: replayOmitsFields ? nil : $0.opaqueFields,
                serverDate: $0.serverDate)
        }
        try await fetchKnownRecords(replay, inventory: true, sync: replica.sync, generation: returned)
        let pending = try await reviewPending(in: replica, generation: returned)
        for record in original {
            let offered = try #require(pending.first { $0.key == record.value.key })
            #expect(offered.opaqueFields == Data([22]))
            #expect(offered.systemFields == record.systemFields)
        }
        expectConsistent(replica.db)
    }

    @Test func returningInventoryCannotResurrectFieldsClearedByANewerRecord() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let original = try await fetchKnownFields(in: replica)
        let second = try await enterReviewAccount(in: replica)
        let cleared = original.map {
            SyncFetchedRecord(value: $0.value, systemFields: Data([2]), serverDate: replica.captures.at(2))
        }
        try await fetchKnownRecords(cleared, sync: replica.sync, generation: second)
        let returned = try await returnToReviewAccount(in: replica, generation: second)
        try await fetchKnownRecords(original, inventory: true, sync: replica.sync, generation: returned)
        let pending = try await reviewPending(in: replica, generation: returned)
        for record in original {
            let offered = try #require(pending.first { $0.key == record.value.key })
            #expect(offered.value != nil)
            #expect(offered.opaqueFields == nil)
            #expect(offered.systemFields == record.systemFields)
        }
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func returningRespectsNewerDestinationEvidence(hasObservedClear: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let original = try await fetchKnownFields(in: replica)
        let second = try await enterReviewAccount(in: replica)
        let fields = Data([22])
        let source = original.map {
            SyncFetchedRecord(
                value: $0.value, systemFields: Data([2]), opaqueFields: fields, serverDate: replica.captures.at(1))
        }
        try await fetchKnownRecords(source, sync: replica.sync, generation: second)
        let destinationDate = replica.captures.at(2)
        let destinationZone = replica.zone.uuidString
        try await replica.db.pool.write { db in
            // A v7 evidence row has no record of whether a nil archive was observed or cleared locally.
            try db.execute(
                sql: """
                    UPDATE sync_record SET opaque_fields = NULL, opaque_fields_floor = ?, server_modified_at = ?
                    WHERE zone_identity = ?
                    """,
                arguments: [
                    hasObservedClear ? destinationDate.stored : nil, destinationDate.stored, destinationZone,
                ])
        }
        let returned = try await returnToReviewAccount(in: replica, generation: second)
        let replay = original.map {
            SyncFetchedRecord(value: $0.value, systemFields: $0.systemFields, serverDate: destinationDate)
        }
        try await fetchKnownRecords(replay, inventory: true, sync: replica.sync, generation: returned)
        let pending = try await reviewPending(in: replica, generation: returned)
        for record in original {
            let offered = try #require(pending.first { $0.key == record.value.key })
            #expect(offered.opaqueFields == (hasObservedClear ? nil : fields))
            #expect(offered.systemFields == record.systemFields)
        }
        expectConsistent(replica.db)
    }

    @Test func sameDestinationConsentPreservesInterruptedSoftDeleteEvidence() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let pair = try makeReviewPair(in: replica)
        try await fetchKnownRecords(pair, sync: replica.sync, generation: replica.generation)
        try await fetchReviewDeletes(pair, in: replica, minute: 1)
        guard case .note(var note) = pair[0].value else { throw KnotError.unexpected }
        _ = try await replica.notes.restore(.note(note.id))
        note.deletedAt = replica.captures.at(2)
        let soft = SyncFetchedRecord(
            value: .note(note), systemFields: Data([2]), opaqueFields: Data([22]), serverDate: replica.captures.at(3))
        let interrupted = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch([soft], fetch: interrupted, generation: replica.generation)
        try await replica.sync.setQuestion(.restoredStore, generation: replica.generation)
        try await replica.sync.answer(.restoredStore, .upload, generation: replica.generation)
        let noteID = note.id
        #expect(
            try await replica.db.pool.read { db in
                try Bool.fetchOne(
                    db,
                    sql: """
                        SELECT remote_deleted = 1 AND held_live_digest IS NOT NULL AND system_fields IS NOT NULL
                            AND server_modified_at IS NOT NULL
                        FROM sync_record WHERE record_type = 'note' AND record_id = ?
                        """, arguments: [noteID.description])
            } == true)
        try await fetchKnownRecords([], inventory: true, sync: replica.sync, generation: replica.generation)
        let stored = try #require(await replica.notes.note(noteID))
        #expect(stored.note.deletedAt != nil)
        let offers = try await replica.pending(replica.sync.beginSend(generation: replica.generation))
        #expect(!offers.contains { $0.key == soft.value.key })
        expectConsistent(replica.db)
    }

    @Test func returningWhileLocallyDeletedKeepsFieldsForRestoreBeforeSend() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let pair = try makeReviewPair(in: replica)
        guard case .note(let note) = pair[0].value, case .segment(let segment, _) = pair[1].value else {
            throw KnotError.unexpected
        }
        try await fetchKnownRecords(pair, sync: replica.sync, generation: replica.generation)
        try await fetchReviewDeletes(pair, in: replica, minute: 1)
        _ = try await replica.notes.restore(.note(note.id))
        _ = try await replica.notes.restore(.segment(segment.id))
        let second = try await enterReviewAccount(in: replica)
        let newer = pair.map {
            SyncFetchedRecord(
                value: $0.value, systemFields: Data([2]), opaqueFields: Data([22]), serverDate: replica.captures.at(2))
        }
        try await fetchKnownRecords(newer, sync: replica.sync, generation: second)
        _ = try await replica.notes.delete(.segment(segment.id))
        _ = try await replica.notes.delete(.note(note.id))
        let returned = try await returnToReviewAccount(in: replica, generation: second)
        _ = try await replica.notes.restore(.note(note.id))
        _ = try await replica.notes.restore(.segment(segment.id))
        try await fetchKnownRecords([], inventory: true, sync: replica.sync, generation: returned)
        let pending = try await reviewPending(in: replica, generation: returned)
        for record in pair {
            let offered = try #require(pending.first { $0.key == record.value.key })
            #expect(offered.value != nil)
            #expect(offered.value?.deletedAt == nil)
            #expect(offered.opaqueFields == Data([22]))
            #expect(offered.systemFields == nil)
        }
        expectConsistent(replica.db)
    }

    #if os(macOS)
        @Test(arguments: [false, true])
        func copyUpgradesReadableLegacyAlongsideForeignArchivesWithoutEditingTheLiveStore(asTool: Bool) async throws {
            let folders = TemporaryFolders()
            defer { folders.removeAll() }
            let unavailable = KeychainInstallIdentity(
                read: { (errSecMissingEntitlement, nil) }, add: { _ in errSecSuccess })
            let identity = StoreInstallIdentity(id: UUID())
            var hooks = StoreHooks()
            hooks.processSyncInstallID = UUID()
            let replica = try await Replica(
                in: folders.make(), hooks: hooks, installIdentity: asTool ? identity : unavailable)
            let records = try await fetchKnownFields(in: replica)
            let setting = try #require(records.first { $0.value.key.kind == .setting })
            let legacy = try #require(try replica.db.syncPrivacy.seal(setting.opaqueFields))
            let foreignPrivacy = SyncPrivacy(installID: UUID(), storeSecret: replica.db.secret)
            let foreign = try #require(try foreignPrivacy.seal(Data("Foreign synthetic legacy fields".utf8)))
            let missingID: NoteID = replica.captures.ids.make()
            try await replica.db.pool.write { db in
                try db.execute(
                    sql: "UPDATE sync_record SET opaque_fields = ? WHERE record_type = 'setting'",
                    arguments: [legacy])
                try db.execute(
                    sql: """
                        INSERT INTO sync_record (
                            account_digest, environment, zone_identity, record_type, record_id, opaque_fields)
                        SELECT account_digest, environment, zone_identity, 'note', ?, ?
                        FROM sync_record WHERE record_type = 'setting'
                        """, arguments: [missingID.description, foreign])
            }
            try replica.db.close()

            let source = try StoreDatabase.open(
                locations: replica.db.locations, role: asTool ? .tool : .app, hooks: hooks,
                installIdentity: asTool ? identity : unavailable, toolAccessCheck: { true })
            defer { try? source.close() }
            let copy = folders.make().appending(path: "export.sqlite")
            try source.writeCopy(to: copy)
            let snapshot = try DatabaseQueue(
                path: copy.path, configuration: StoreDatabase.configuration(readonly: true))
            #expect(
                try await snapshot.read { db in
                    try Data.fetchOne(
                        db, sql: "SELECT opaque_fields FROM sync_record WHERE record_id = ?",
                        arguments: [missingID.description])
                } == foreign)
            try snapshot.close()
            #expect(
                try await source.pool.read { db in
                    try Data.fetchOne(db, sql: "SELECT opaque_fields FROM sync_record WHERE record_type = 'setting'")
                } == legacy)
            let locations = StoreLocations.testing(root: folders.make())
            _ = try StoreCopies.restore(copy, at: locations)
            let restored = try StoreDatabase.open(
                locations: locations, role: .app, installIdentity: StoreInstallIdentity(id: UUID()))
            defer { try? restored.close() }
            let sync = SyncRepository(notes: NoteRepository(database: restored))
            let account = try await sync.transitionAccount(
                "synthetic-first", environment: .development, generation: sync.beginRun())
            let generation = try await sync.observeZone(replica.zone, generation: account)
            let question: SyncQuestion = asTool ? .restoredStore : .accountChanged
            #expect(try await sync.question() == question)
            try await sync.answer(question, .upload, generation: generation)
            try await fetchKnownRecords([], inventory: true, sync: sync, generation: generation)
            let send = try await sync.beginSend(generation: generation)
            let pending = try await sync.nextPendingRecords(send: send, generation: generation) { _ in
                .include(fieldBytes: 100)
            }
            let offered = try #require(pending.first { $0.key == setting.value.key })
            #expect(offered.opaqueFields == setting.opaqueFields)
            #expect(offered.systemFields == nil)
        }
    #endif

    @Test func aDamagedFormatMarkerRefusesRehomeAndKeepsTheSourceBytes() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let identity = StoreInstallIdentity(id: UUID())
        let replica = try await Replica(in: folders.make(), installIdentity: identity)
        _ = try await fetchKnownFields(in: replica)
        let original = try await replica.db.pool.read { db in
            try Data.fetchOne(db, sql: "SELECT opaque_fields FROM sync_record WHERE record_type = 'setting'")
        }
        var corrupt = try #require(original)
        corrupt[corrupt.startIndex] ^= 1
        let damaged = corrupt
        try await replica.db.pool.write { db in
            try db.execute(
                sql: "UPDATE sync_record SET opaque_fields = ? WHERE record_type = 'setting'", arguments: [damaged])
        }
        try replica.db.close()
        let db = try StoreDatabase.open(locations: replica.db.locations, role: .app, installIdentity: identity)
        defer { try? db.close() }
        let sync = SyncRepository(notes: NoteRepository(database: db))
        let generation = try await sync.observeZone(UUID(), generation: sync.beginRun())
        let question = SyncQuestion.zoneRemoved(.deleted)
        await expectFailure(.storeDamaged) { try await sync.answer(question, .upload, generation: generation) }
        #expect(try await sync.question() == question)
        #expect(
            try await db.pool.read { connection in
                try Data.fetchAll(
                    connection, sql: "SELECT opaque_fields FROM sync_record WHERE record_type = 'setting'")
            } == [damaged])
    }

    private func makeReviewPair(in replica: Replica) throws -> [SyncFetchedRecord] {
        let id: NoteID = replica.captures.ids.make()
        return [
            .note(Note(id: id, createdAt: Captures.base)),
            .segment(try replica.segment(in: id), assetUpload: nil),
        ].map {
            SyncFetchedRecord(
                value: $0, systemFields: Data([1]), opaqueFields: Data([11]), serverDate: Captures.base)
        }
    }

    private func reviewSoftDelete(
        _ record: SyncFetchedRecord, in replica: Replica, minute: Double
    ) throws -> SyncFetchedRecord {
        guard case .note(var note) = record.value else { throw KnotError.unexpected }
        let date = replica.captures.at(minute)
        note.deletedAt = date
        return SyncFetchedRecord(
            value: .note(note), systemFields: Data([UInt8(minute)]), opaqueFields: record.opaqueFields, serverDate: date
        )
    }

    private func fetchReviewDeletes(_ records: [SyncFetchedRecord], in replica: Replica, minute: Double) async throws {
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [],
            deletions: records.map { SyncRemoteDeletion(key: $0.value.key, serverDate: replica.captures.at(minute)) },
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
    }

    private func enterReviewAccount(in replica: Replica) async throws -> SyncGeneration {
        let account = try await replica.sync.transitionAccount(
            "synthetic-second", environment: .development, generation: replica.generation)
        let generation = try await replica.sync.observeZone(UUID(), generation: account)
        try await replica.sync.answer(.accountChanged, .upload, generation: generation)
        return generation
    }

    private func returnToReviewAccount(in replica: Replica, generation: SyncGeneration) async throws -> SyncGeneration {
        let returned = try await replica.sync.transitionAccount(
            "synthetic-first", environment: .development, generation: generation)
        try await replica.sync.answer(.accountChanged, .upload, generation: returned)
        return returned
    }

    private func reviewPending(in replica: Replica, generation: SyncGeneration) async throws -> [SyncPendingRecord] {
        let send = try await replica.sync.beginSend(generation: generation)
        return try await replica.sync.nextPendingRecords(send: send, generation: generation) { _ in
            .include(fieldBytes: 100)
        }
    }
}
