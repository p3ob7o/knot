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

    private func fetchKnownFields(in replica: Replica) async throws -> [SyncFetchedRecord] {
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
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(records, fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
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
