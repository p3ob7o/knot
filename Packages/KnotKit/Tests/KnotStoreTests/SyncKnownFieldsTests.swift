import Foundation
import GRDB
import KnotCore
import KnotTestSupport
import Security
import Testing

@testable import KnotStore

extension SyncStoreTests {
    enum KnownFieldsDestination: CaseIterable {
        case replacement, replacementAfterConsent, account, environment
    }

    @Test(arguments: KnownFieldsDestination.allCases)
    func knownRecordFieldsFollowTheAuthorizedDestination(destination: KnownFieldsDestination) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let records = try await fetchKnownFields(in: replica)

        let replacement = UUID()
        var generation = replica.generation
        let question: SyncQuestion
        switch destination {
        case .replacement, .replacementAfterConsent:
            let observed = destination == .replacement ? replacement : nil
            generation = try await replica.sync.observeZone(observed, generation: generation)
            question = .zoneRemoved(.deleted)
        case .account:
            generation = try await replica.sync.transitionAccount(
                "synthetic-second", environment: .development, generation: generation)
            generation = try await replica.sync.observeZone(replacement, generation: generation)
            question = .accountChanged
        case .environment:
            generation = try await replica.sync.transitionAccount(
                "synthetic-first", environment: .production, generation: generation)
            generation = try await replica.sync.observeZone(replacement, generation: generation)
            question = .environmentChanged
        }
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .keepPaused, generation: generation)
        let paused = try await replica.sync.beginSend(generation: generation)
        #expect(
            try await replica.sync.nextPendingRecords(send: paused, generation: generation) { _ in
                .include(fieldBytes: 100)
            }.isEmpty)
        #expect(try await replica.sync.question() == question)
        try await replica.sync.answer(question, .upload, generation: generation)
        if destination == .replacementAfterConsent {
            generation = try await replica.sync.observeZone(replacement, generation: generation)
        }
        try await expectKnownFieldsUpload(
            records, in: replica.db, sync: replica.sync, generation: generation, zone: replacement)
    }

    @Test func knownRecordFieldsSurviveInstallRotationAndAreSealedInDatabaseAndCopy() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make(), installIdentity: StoreInstallIdentity(id: UUID()))
        let records = try await fetchKnownFields(in: replica)
        let copy = folders.make().appending(path: "synthetic.sqlite")
        try replica.db.writeCopy(to: copy)
        try replica.db.close()
        for path in [replica.db.locations.database, copy] {
            let bytes = try Data(contentsOf: path)
            for record in records {
                let opaque = try #require(record.opaqueFields)
                #expect(bytes.range(of: opaque) == nil)
                #expect(bytes.range(of: record.systemFields) == nil)
            }
        }
        let reopened = try StoreDatabase.open(
            locations: replica.db.locations, role: .app, installIdentity: StoreInstallIdentity(id: UUID()))
        defer { try? reopened.close() }
        #expect(reopened.didRotateDeviceID)
        try await expectKnownFieldsAfterReopen(records, in: reopened, zone: replica.zone, question: .restoredStore)
    }

    #if os(macOS)
        @Test func knownRecordFieldsSurviveALocalMacRestartWithoutKeychainAccess() async throws {
            let folders = TemporaryFolders()
            defer { folders.removeAll() }
            let unavailable = KeychainInstallIdentity(
                read: { (errSecMissingEntitlement, nil) }, add: { _ in errSecSuccess })
            var firstHooks = StoreHooks()
            firstHooks.processSyncInstallID = UUID()
            let replica = try await Replica(in: folders.make(), hooks: firstHooks, installIdentity: unavailable)
            let records = try await fetchKnownFields(in: replica)
            let originalScope = replica.db.syncPrivacy.partition("synthetic-first")
            try replica.db.close()

            var secondHooks = StoreHooks()
            secondHooks.processSyncInstallID = UUID()
            let reopened = try StoreDatabase.open(
                locations: replica.db.locations, role: .app, hooks: secondHooks, installIdentity: unavailable)
            defer { try? reopened.close() }
            #expect(!reopened.didRotateDeviceID)
            #expect(reopened.syncPrivacy.partition("synthetic-first") != originalScope)
            try await expectKnownFieldsAfterReopen(records, in: reopened, zone: replica.zone, question: .accountChanged)
        }
    #endif

    @Test func readableLegacyFieldArchivesAreRekeyedWhenTheyMove() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make(), installIdentity: StoreInstallIdentity(id: UUID()))
        let records = try await fetchKnownFields(in: replica)
        let privacy = replica.db.syncPrivacy
        try await replica.db.pool.write { db in
            for record in records {
                let key = record.value.key
                try db.execute(
                    sql: "UPDATE sync_record SET opaque_fields = ? WHERE record_type = ? AND record_id = ?",
                    arguments: [try privacy.seal(record.opaqueFields), key.kind.rawValue, key.id])
            }
        }
        let replacement = UUID()
        let generation = try await replica.sync.observeZone(replacement, generation: replica.generation)
        try await replica.sync.answer(.zoneRemoved(.deleted), .upload, generation: generation)
        try replica.db.close()

        let reopened = try StoreDatabase.open(
            locations: replica.db.locations, role: .app, installIdentity: StoreInstallIdentity(id: UUID()))
        defer { try? reopened.close() }
        try await expectKnownFieldsAfterReopen(records, in: reopened, zone: replacement, question: .restoredStore)
    }

    @Test func keepingLocalAfterLargeDeletionProtectsMissingRecordsUntilTheyUpload() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let pairs = try (0..<2).map { index in
            let noteID: NoteID = replica.captures.ids.make()
            let values: [SyncValue] = [
                .note(Note(id: noteID, createdAt: Captures.base)),
                .segment(try replica.segment(in: noteID), assetUpload: nil),
            ]
            return values.map {
                SyncFetchedRecord(
                    value: $0, systemFields: Data([1]),
                    opaqueFields: Data("Future \(index) \($0.key.kind.rawValue)".utf8), serverDate: Captures.base)
            }
        }
        try await fetchKnownRecords(pairs.flatMap { $0 }, sync: replica.sync, generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        try await fetchKnownRecords(
            [], inventory: true, legacyPause: question, sync: replica.sync, generation: replica.generation)
        try await replica.sync.answer(question, .upload, generation: replica.generation)
        let initialSend = try await replica.sync.beginSend(generation: replica.generation)
        let initial = try await replica.pending(initialSend)
        for record in pairs.flatMap({ $0 }) {
            let offered = try #require(initial.first { $0.key == record.value.key })
            #expect(offered.opaqueFields == record.opaqueFields)
            #expect(offered.systemFields == nil)
        }

        let returned = pairs[0].map {
            SyncFetchedRecord(
                value: $0.value, systemFields: Data([2]), opaqueFields: $0.opaqueFields,
                serverDate: replica.captures.at(1))
        }
        try await fetchKnownRecords(returned, inventory: true, sync: replica.sync, generation: replica.generation)
        #expect(try await replica.sync.question() == nil)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        for record in pairs[1] {
            let upload = try #require(pending.first { $0.key == record.value.key })
            let value = try #require(upload.value)
            #expect(value.deletedAt == nil)
            #expect(upload.opaqueFields == record.opaqueFields)
            #expect(upload.systemFields == nil)
        }
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func returningToAnEarlierAccountKeepsTheNewestFields(previouslyDeleted: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let sync = replica.sync
        let value = SyncValue.setting(.appendWindow, value: "10")
        let old = SyncFetchedRecord(
            value: value, systemFields: Data([1]), opaqueFields: Data([11]), serverDate: Captures.base)
        try await fetchKnownRecords([old], sync: sync, generation: replica.generation)
        if previouslyDeleted {
            let fetch = try await sync.beginFetch(fullInventory: false, generation: replica.generation)
            let deletion = SyncRemoteDeletion(key: value.key, serverDate: replica.captures.at(1))
            _ = try await sync.applyFetchedBatch(
                [], deletions: [deletion], fetch: fetch, generation: replica.generation)
            _ = try await sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
            #expect(
                try await replica.db.pool.read { db in
                    try Bool.fetchOne(
                        db,
                        sql: "SELECT remote_deleted FROM sync_record WHERE record_type = 'setting' AND record_id = ?",
                        arguments: [value.key.id])
                } == true)
        }
        let account = try await sync.transitionAccount(
            "synthetic-second", environment: .development, generation: replica.generation)
        let second = try await sync.observeZone(UUID(), generation: account)
        try await sync.answer(.accountChanged, .upload, generation: second)
        let newer = SyncFetchedRecord(
            value: value, systemFields: Data([2]), opaqueFields: Data([22]), serverDate: replica.captures.at(2))
        try await fetchKnownRecords([newer], sync: sync, generation: second)
        if !previouslyDeleted {
            // A development store from before the move could retain a copy in both scopes.
            let previousZone = replica.zone.uuidString
            let privacy = replica.db.syncPrivacy
            try await replica.db.pool.write { db in
                try db.execute(
                    sql: "UPDATE sync_record SET opaque_fields = ? WHERE zone_identity = ? AND record_type = 'setting'",
                    arguments: [try privacy.seal(old.opaqueFields), previousZone])
            }
        }

        let returned = try await sync.transitionAccount(
            "synthetic-first", environment: .development, generation: second)
        #expect(try await sync.zoneIdentity(generation: returned) == replica.zone)
        try await sync.answer(.accountChanged, .upload, generation: returned)
        if previouslyDeleted {
            #expect(
                try await sync.read { control in
                    guard let zone = try control.activeZone() else { throw KnotError.unexpected }
                    return try Bool.fetchOne(
                        control.db,
                        sql: """
                            SELECT remote_deleted = 0 AND synced_digest IS NULL AND server_modified_at IS NULL
                                AND system_fields IS NULL AND held_live_digest IS NULL FROM sync_record
                            WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                                AND record_type = 'setting' AND record_id = ?
                            """, arguments: zone + [value.key.id])
                } == true)
        }
        try await fetchKnownRecords([], inventory: true, sync: sync, generation: returned)
        let send = try await sync.beginSend(generation: returned)
        let pending = try await sync.nextPendingRecords(send: send, generation: returned) { _ in
            .include(fieldBytes: 100)
        }
        let upload = try #require(pending.first { $0.key == value.key })
        #expect(upload.value == value)
        #expect(upload.opaqueFields == newer.opaqueFields)
        #expect(upload.systemFields == (previouslyDeleted ? nil : old.systemFields))
        expectConsistent(replica.db)
    }

    @Test func reopeningRekeysLegacyFieldsBeforeCopyingTheStore() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let identity = StoreInstallIdentity(id: UUID())
        let replica = try await Replica(in: folders.make(), installIdentity: identity)
        let record = SyncFetchedRecord(
            value: .setting(.appendWindow, value: "10"), systemFields: Data([1]),
            opaqueFields: Data("Synthetic legacy setting field".utf8), serverDate: Captures.base)
        try await fetchKnownRecords([record], sync: replica.sync, generation: replica.generation)
        let privacy = replica.db.syncPrivacy
        try await replica.db.pool.write { db in
            try db.execute(
                sql: "UPDATE sync_record SET opaque_fields = ? WHERE record_type = 'setting' AND record_id = ?",
                arguments: [try privacy.seal(record.opaqueFields), record.value.key.id])
        }
        try replica.db.close()

        let original = try StoreDatabase.open(locations: replica.db.locations, role: .app, installIdentity: identity)
        defer { try? original.close() }
        let copy = folders.make().appending(path: "synthetic.sqlite")
        try original.writeCopy(to: copy)
        let locations = StoreLocations.testing(root: folders.make())
        _ = try StoreCopies.restore(copy, at: locations)
        let restored = try StoreDatabase.open(
            locations: locations, role: .app, installIdentity: StoreInstallIdentity(id: UUID()))
        defer { try? restored.close() }
        let sync = SyncRepository(notes: NoteRepository(database: restored))
        let account = try await sync.transitionAccount(
            "synthetic-first", environment: .development, generation: sync.beginRun())
        let generation = try await sync.observeZone(replica.zone, generation: account)
        #expect(try await sync.question() == .restoredStore)
        try await sync.answer(.restoredStore, .upload, generation: generation)
        try await fetchKnownRecords([], inventory: true, sync: sync, generation: generation)
        let send = try await sync.beginSend(generation: generation)
        let pending = try await sync.nextPendingRecords(send: send, generation: generation) { _ in
            .include(fieldBytes: 100)
        }
        let upload = try #require(pending.first { $0.key == record.value.key })
        #expect(upload.opaqueFields == record.opaqueFields)
        #expect(upload.systemFields == nil)
        expectConsistent(restored)
    }

    func fetchKnownRecords(
        _ records: [SyncFetchedRecord], inventory: Bool = false, legacyPause: SyncQuestion? = nil,
        sync: SyncRepository, generation: SyncGeneration
    ) async throws {
        let fetch = try await sync.beginFetch(fullInventory: inventory, generation: generation)
        _ = try await sync.applyFetchedBatch(records, fetch: fetch, generation: generation)
        if let legacyPause {
            try await stageLegacyLargeDelete(legacyPause, fetch: fetch, using: sync, generation: generation)
        } else {
            _ = try await sync.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        }
    }

    /// The earlier build reconciled inventory before persisting its pause and kept the staging.
    func stageLegacyLargeDelete(
        _ question: SyncQuestion, fetch: UUID, using sync: SyncRepository, generation: SyncGeneration,
        opaqueInventoryZones: Set<String> = []
    ) async throws {
        try await sync.write { tx, control in
            _ = try control.checked(generation)
            #expect(control.fetchID == fetch.uuidString)
            if control.inventory {
                let zone = try #require(try control.activeZone())
                let partition = try #require(control.partition)
                let merge = SyncMerge(tx: tx, zone: zone, fetchID: fetch.uuidString, inventory: true)
                let horizon = try merge.inventoryHorizon(observed: control.state()?["newest_server_date"])
                if let horizon { try merge.holdMissingInventory(at: Date(stored: horizon)) }
                try merge.holdMissingOpaqueRecords(in: opaqueInventoryZones, newest: horizon)
                try tx.db.execute(
                    sql: """
                        UPDATE sync_state SET inventory_zone_identity = NULL
                        WHERE account_digest = ? AND environment = ?
                        """, arguments: partition)
            }
            try control.setQuestion(question)
        }
    }

    func fetchKnownFields(in replica: Replica) async throws -> [SyncFetchedRecord] {
        let id: NoteID = replica.captures.ids.make()
        let values: [SyncValue] = [
            .note(Note(id: id, createdAt: Captures.base)),
            .segment(try replica.segment(in: id), assetUpload: nil),
            .setting(.appendWindow, value: "10"),
        ]
        let records = values.map {
            SyncFetchedRecord(
                value: $0, systemFields: Data("Synthetic CloudKit system archive".utf8),
                opaqueFields: Data("Synthetic future \($0.key.kind.rawValue) field payload with value 42".utf8),
                serverDate: Captures.base)
        }
        try await fetchKnownRecords(records, sync: replica.sync, generation: replica.generation)
        #expect(try await replica.sync.diagnostics().synced == records.count)
        return records
    }

    private func expectKnownFieldsAfterReopen(
        _ records: [SyncFetchedRecord], in db: StoreDatabase, zone: UUID, question: SyncQuestion
    ) async throws {
        let sync = SyncRepository(notes: NoteRepository(database: db))
        let account = try await sync.transitionAccount(
            "synthetic-first", environment: .development, generation: sync.beginRun())
        let generation = try await sync.observeZone(zone, generation: account)
        #expect(try await sync.question() == question)
        try await sync.answer(question, .upload, generation: generation)
        try await expectKnownFieldsUpload(records, in: db, sync: sync, generation: generation, zone: zone)
    }

    private func expectKnownFieldsUpload(
        _ records: [SyncFetchedRecord], in db: StoreDatabase, sync: SyncRepository, generation: SyncGeneration,
        zone: UUID
    ) async throws {
        #expect(
            try await sync.read { control in
                guard let destination = try control.activeZone() else { throw KnotError.unexpected }
                let valid = try Int.fetchOne(
                    control.db,
                    sql: """
                        SELECT COUNT(*) FROM sync_record WHERE account_digest = ? AND environment = ?
                            AND zone_identity = ? AND opaque_fields IS NOT NULL AND system_fields IS NULL
                            AND synced_digest IS NULL AND server_modified_at IS NULL AND remote_deleted = 0
                        """, arguments: destination)
                let total = try Int.fetchOne(
                    control.db, sql: "SELECT COUNT(*) FROM sync_record WHERE opaque_fields IS NOT NULL")
                return valid == records.count && total == records.count
            })
        #expect(try await sync.zoneIdentity(generation: generation) == zone)
        #expect(try await sync.diagnostics().synced == 0)
        let inventory = try await sync.beginFetch(fullInventory: true, generation: generation)
        // Give the inventory a server horizon while omitting all re-homed records.
        let observed = Date(timeInterval: 60, since: Captures.base)
        let other = SyncFetchedRecord(
            value: .note(Note(id: SystemIDGenerator().make(), createdAt: observed)),
            systemFields: Data([7]), serverDate: observed)
        _ = try await sync.applyFetchedBatch([other], fetch: inventory, generation: generation)
        _ = try await sync.settleFetch(inventory, everyZoneSucceeded: true, generation: generation)
        #expect(try await sync.question() == nil)

        let send = try await sync.beginSend(generation: generation)
        let pending = try await sync.nextPendingRecords(send: send, generation: generation) { _ in
            .include(fieldBytes: 100)
        }
        for record in records {
            let upload = try #require(pending.first { $0.key == record.value.key })
            #expect(upload.value?.deletedAt == nil)
            #expect(upload.value != nil)
            #expect(upload.opaqueFields == record.opaqueFields)
            #expect(upload.systemFields == nil)
        }
        try await sync.recordSentBatch(
            pending.map { SyncSentRecord($0, outcome: .unknownItem) }, send: send, generation: generation)
        #expect(try await sync.needsInventory(at: observed, generation: generation) == false)
        expectConsistent(db)

        let retry = try await sync.beginSend(generation: generation)
        let uploads = try await sync.nextPendingRecords(send: retry, generation: generation) { _ in
            .include(fieldBytes: 100)
        }
        #expect(Set(uploads.map(\.key)) == Set(pending.map(\.key)))
        for upload in uploads {
            #expect(upload.opaqueFields == pending.first { $0.key == upload.key }?.opaqueFields)
        }
        try await sync.recordSentBatch(
            uploads.map { SyncSentRecord($0, outcome: .saved(systemFields: Data([8]), serverDate: observed)) },
            send: retry, generation: generation)
        #expect(try await sync.diagnostics().pending == 0)

        let original = try #require(records.first { $0.value.key.kind == .note })
        guard case .note(let note) = original.value else { throw KnotError.unexpected }
        _ = try await NoteRepository(database: db).setTitle("Edited after upload", of: note.id, ifRevision: nil)
        let later = try await sync.beginSend(generation: generation)
        let edits = try await sync.nextPendingRecords(send: later, generation: generation) { _ in
            .include(fieldBytes: 100)
        }
        let edit = try #require(edits.first { $0.key == original.value.key })
        #expect(edit.opaqueFields == original.opaqueFields)
        #expect(edit.systemFields == Data([8]))
        expectConsistent(db)
    }
}
