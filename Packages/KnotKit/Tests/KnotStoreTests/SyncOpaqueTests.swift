import Foundation
import GRDB
import KnotCore
import KnotTestSupport
import Security
import Testing

@testable import KnotStore

extension SyncStoreTests {
    static func opaque(_ type: String = "FutureRecord", zone: String = "Stream") -> SyncFetchedOpaqueRecord {
        SyncFetchedOpaqueRecord(
            key: SyncOpaqueKey(zoneName: zone, recordType: type, recordID: "synthetic-record"),
            payload: Data("Synthetic future payload with unknown fields".utf8),
            systemFields: Data("Synthetic archive with private server metadata".utf8), serverDate: Captures.base)
    }

    @Test func opaqueRecordsSurviveReopeningAndAreSealedInTheDatabaseAndCopy() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let root = folders.make()
        let identity = StoreInstallIdentity(id: UUID())
        let replica = try await Replica(in: root, installIdentity: identity)
        let original = Self.opaque()
        let otherType = Self.opaque("AnotherRecord")
        let otherZone = Self.opaque(zone: "FutureZone")
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueRecords: [original, otherType, otherZone], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let copy = folders.make().appending(path: "synthetic.sqlite")
        try replica.db.writeCopy(to: copy)
        try replica.db.close()
        for url in [replica.db.locations.database, copy] {
            let bytes = try Data(contentsOf: url)
            #expect(bytes.range(of: original.payload) == nil)
            #expect(bytes.range(of: original.systemFields) == nil)
        }

        let reopened = try StoreDatabase.open(
            locations: .testing(root: root), role: .app, installIdentity: identity)
        defer { try? reopened.close() }
        let sync = SyncRepository(notes: NoteRepository(database: reopened))
        let generation = try await sync.beginRun()
        for entry in [original, otherType, otherZone] {
            let retained = try #require(await sync.opaqueRecord(entry.key, generation: generation))
            #expect(retained.key == entry.key)
            #expect(retained.payload == entry.payload)
            #expect(retained.systemFields == entry.systemFields)
            #expect(retained.pendingVersion == nil)
        }
        #expect(try await sync.diagnostics().synced == 3)
        #expect(try await sync.diagnostics().pending == 0)
        expectConsistent(reopened)
    }

    enum OpaqueDestination: CaseIterable {
        case replacement, replacementAfterConsent, environment, account, current
    }

    @Test(arguments: OpaqueDestination.allCases)
    func opaqueUploadsWaitForConsentAndUseTheAuthorizedDestination(destination: OpaqueDestination) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let record = Self.opaque()
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueRecords: [record], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        var generation = replica.generation
        let question: SyncQuestion
        switch destination {
        case .replacement:
            generation = try await replica.sync.observeZone(UUID(), generation: generation)
            question = .zoneRemoved(.deleted)
        case .replacementAfterConsent:
            generation = try await replica.sync.observeZone(nil, loss: .purged, generation: generation)
            question = .zoneRemoved(.purged)
        case .environment:
            generation = try await replica.sync.transitionAccount(
                "synthetic-first", environment: .production, generation: generation)
            generation = try await replica.sync.observeZone(UUID(), generation: generation)
            question = .environmentChanged
        case .account:
            generation = try await replica.sync.transitionAccount(
                "synthetic-second", environment: .development, generation: generation)
            generation = try await replica.sync.observeZone(UUID(), generation: generation)
            question = .accountChanged
        case .current:
            question = .restoredStore
            try await replica.sync.setQuestion(question, generation: generation)
        }
        #expect(try await replica.sync.question() == question)
        let paused = try await replica.sync.beginSend(generation: generation)
        #expect(try await replica.sync.pendingOpaqueRecords(send: paused, generation: generation).isEmpty)
        try await replica.sync.answer(question, .upload, generation: generation)
        if destination == .replacementAfterConsent {
            generation = try await replica.sync.observeZone(UUID(), generation: generation)
        }

        let empty = try await replica.sync.beginFetch(fullInventory: true, generation: generation)
        // A fresh destination has no acknowledgement to reconcile. In the current zone
        // an inventory of other record kinds does not establish absence of opaque records.
        _ = try await replica.sync.settleFetch(
            empty, everyZoneSucceeded: true, opaqueInventoryZones: destination == .current ? [] : ["Stream"],
            generation: generation)
        let send = try await replica.sync.beginSend(generation: generation)
        let pending = try await replica.sync.pendingOpaqueRecords(send: send, generation: generation, limit: 1)
        let offered = try #require(pending.first)
        #expect(offered.key == record.key)
        #expect(offered.payload == record.payload)
        let expectedFields = destination == .current ? record.systemFields : nil
        #expect(offered.systemFields == expectedFields)
        #expect(
            try await replica.sync.pendingOpaqueRecords(send: send, generation: generation, after: offered.key)
                .isEmpty)
        let stale = SyncGeneration(run: generation.run - 1, account: generation.account)
        await expectFailure(.cancelled) {
            try await replica.sync.acknowledgeOpaqueSave(
                offered, systemFields: Data([42]), serverDate: Captures.base, send: send, generation: stale)
        }
        try await replica.sync.acknowledgeOpaqueSave(
            offered, systemFields: Data([42]), serverDate: Captures.base, send: send, generation: generation)
        #expect(try await replica.sync.pendingOpaqueRecords(send: send, generation: generation).isEmpty)
        #expect(try await replica.sync.opaqueRecord(record.key, generation: generation)?.systemFields == Data([42]))
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func opaqueDeletesRequireSuccessfulSettlement(inventory: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let gone = Self.opaque()
        let kept = Self.opaque(zone: "OtherZone")
        let fetch = try await replica.sync.beginFetch(fullInventory: inventory, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueRecords: [gone, kept], fetch: fetch, generation: replica.generation)

        if inventory {
            _ = try await replica.sync.applyFetchedBatch(
                [], opaqueDeletions: [SyncOpaqueDeletion(key: gone.key, serverDate: replica.captures.at(-1))],
                fetch: fetch, generation: replica.generation)
            // Restarting an inventory discards sightings from the interrupted pass.
            let restarted = try await replica.sync.beginFetch(
                fullInventory: true, restartInventory: true, generation: replica.generation)
            #expect(restarted == fetch)
        } else {
            _ = try await replica.sync.applyFetchedBatch(
                [], opaqueDeletions: [SyncOpaqueDeletion(key: gone.key, serverDate: replica.captures.at(1))],
                fetch: fetch, generation: replica.generation)
            let replayed = SyncOpaqueDeletion(key: kept.key, serverDate: replica.captures.at(-1))
            _ = try await replica.sync.applyFetchedBatch(
                [], opaqueDeletions: [replayed], fetch: fetch, generation: replica.generation)
        }

        _ = try await replica.sync.settleFetch(
            fetch, everyZoneSucceeded: false, opaqueInventoryZones: ["Stream"], generation: replica.generation)
        #expect(try await replica.sync.opaqueRecord(gone.key, generation: replica.generation) != nil)
        _ = try await replica.sync.settleFetch(
            fetch, everyZoneSucceeded: true, opaqueInventoryZones: ["Stream"], generation: replica.generation)
        #expect(try await replica.sync.opaqueRecord(gone.key, generation: replica.generation) == nil)
        #expect(try await replica.sync.opaqueRecord(kept.key, generation: replica.generation)?.payload == kept.payload)

        let replacement = try await replica.sync.observeZone(UUID(), generation: replica.generation)
        try await replica.sync.answer(.zoneRemoved(.deleted), .upload, generation: replacement)
        let next = try await replica.sync.beginFetch(fullInventory: false, generation: replacement)
        _ = try await replica.sync.settleFetch(next, everyZoneSucceeded: true, generation: replacement)
        let send = try await replica.sync.beginSend(generation: replacement)
        let pending = try await replica.sync.pendingOpaqueRecords(send: send, generation: replacement)
        #expect(pending.map(\.key) == [kept.key])
        expectConsistent(replica.db)
    }
    @Test func largeDeleteConsentKeepsOpaquePayloadsAndDiscardsOnlyStaleSystemFields() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        _ = try await replica.record()
        _ = try await replica.record(2)
        try await replica.fetchReady()
        let firstSend = try await replica.sync.beginSend(generation: replica.generation)
        let known = try await replica.pending(firstSend)
        try await replica.acknowledge(known, send: firstSend)

        let missing = Self.opaque()
        let reportedKey = Self.opaque("ExplicitlyDeleted").key
        let reported = SyncFetchedOpaqueRecord(
            key: reportedKey, payload: Data("Retained synthetic payload".utf8), systemFields: Data([1]),
            serverDate: replica.captures.at(1))
        let outside = Self.opaque(zone: "NotEnumerated")
        let initial = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueRecords: [missing, reported, outside], fetch: initial, generation: replica.generation)
        _ = try await replica.sync.settleFetch(initial, everyZoneSucceeded: true, generation: replica.generation)

        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueDeletions: [SyncOpaqueDeletion(key: reported.key, serverDate: replica.captures.at(2))],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(
            fetch, everyZoneSucceeded: true, opaqueInventoryZones: ["Stream"], generation: replica.generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await replica.sync.question() == question)
        #expect(try await replica.sync.diagnostics().synced == 7)

        try await replica.sync.answer(question, .upload, generation: replica.generation)
        for minute in [0.0, 1.0, 1.5, 2.0] {
            let replay = SyncFetchedOpaqueRecord(
                key: reported.key, payload: Data("Stale synthetic payload".utf8), systemFields: Data([0]),
                serverDate: replica.captures.at(minute))
            try await fetchOpaque(replay, replica: replica)
            let kept = try #require(await replica.sync.opaqueRecord(reported.key, generation: replica.generation))
            #expect(kept.payload == reported.payload)
            #expect(kept.systemFields == nil)
            #expect(kept.pendingVersion != nil)
        }

        let inventory = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            known.compactMap { $0.value }.map { replica.incoming($0) },
            opaqueDeletions: [SyncOpaqueDeletion(key: reported.key, serverDate: replica.captures.at(2))],
            fetch: inventory, generation: replica.generation)
        _ = try await replica.sync.settleFetch(
            inventory, everyZoneSucceeded: true, opaqueInventoryZones: ["Stream"], generation: replica.generation)
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.sync.pendingOpaqueRecords(send: send, generation: replica.generation)
        #expect(pending.count == 3)
        for entry in [missing, reported, outside] {
            let kept = try #require(pending.first { $0.key == entry.key })
            #expect(kept.payload == entry.payload)
            #expect(kept.systemFields == (entry.key == outside.key ? outside.systemFields : nil))
        }
        let newer = SyncFetchedOpaqueRecord(
            key: reported.key, payload: Data("Newer synthetic payload".utf8), systemFields: Data([3]),
            serverDate: replica.captures.at(3))
        try await fetchOpaque(newer, replica: replica)
        let updated = try #require(await replica.sync.opaqueRecord(reported.key, generation: replica.generation))
        #expect(updated.payload == newer.payload)
        #expect(updated.systemFields == newer.systemFields)
        #expect(updated.pendingVersion == nil)
        expectConsistent(replica.db)
    }

    @Test(arguments: [false, true])
    func replacementZoneConsentSetsAnOpaqueReplayCutoff(hasTombstone: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let retained = Self.opaque()
        try await fetchOpaque(retained, replica: replica)
        let first = try await replica.record()
        let second = try await replica.record(2)
        let sync = replica.sync
        let replacement = UUID()
        let generation = try await sync.observeZone(replacement, generation: replica.generation)
        try await sync.answer(.zoneRemoved(.deleted), .upload, generation: generation)

        if hasTombstone {
            let prior = try await sync.beginFetch(fullInventory: false, generation: generation)
            _ = try await sync.applyFetchedBatch(
                [], opaqueDeletions: [SyncOpaqueDeletion(key: retained.key, serverDate: replica.captures.at(1))],
                fetch: prior, generation: generation)
            _ = try await sync.settleFetch(prior, everyZoneSucceeded: true, generation: generation)
        }
        let moved = try await replica.db.pool.read { db in
            let row = try Row.fetchOne(
                db, sql: "SELECT server_date FROM sync_opaque_record WHERE zone_identity = ?",
                arguments: [replacement.uuidString])
            return (exists: row != nil, date: row?["server_date"] as Double?)
        }
        #expect(moved.exists)
        #expect(moved.date == nil)

        let cutoff = replica.captures.at(2)
        let fetch = try await sync.beginFetch(fullInventory: false, generation: generation)
        _ = try await sync.applyFetchedBatch(
            [],
            deletions: [first, second].map {
                SyncRemoteDeletion(key: SyncRecordKey(.note, $0.noteID.description), serverDate: cutoff)
            },
            opaqueDeletions: [SyncOpaqueDeletion(key: retained.key, serverDate: cutoff)],
            fetch: fetch, generation: generation)
        _ = try await sync.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        let question = SyncQuestion.largeDelete(notes: 2, ofTotal: 2)
        #expect(try await sync.question() == question)
        try await sync.answer(question, .upload, generation: generation)

        for minute in [1.5, 2.0, 3.0] {
            let incoming = SyncFetchedOpaqueRecord(
                key: retained.key, payload: Data("Synthetic replay or newer payload".utf8),
                systemFields: Data([3]), serverDate: replica.captures.at(minute))
            let run = try await sync.beginFetch(fullInventory: false, generation: generation)
            _ = try await sync.applyFetchedBatch(
                [], opaqueRecords: [incoming], fetch: run, generation: generation)
            _ = try await sync.settleFetch(run, everyZoneSucceeded: true, generation: generation)
            let loaded = try #require(await sync.opaqueRecord(retained.key, generation: generation))
            if minute <= 2 {
                #expect(loaded.payload == retained.payload)
                #expect(loaded.systemFields == nil)
                #expect(loaded.pendingVersion != nil)
            } else {
                #expect(loaded.payload == incoming.payload)
                #expect(loaded.systemFields == incoming.systemFields)
                #expect(loaded.pendingVersion == nil)
            }
            expectConsistent(replica.db)
        }
    }

    @Test func opaqueTombstoneRejectsReplaysUntilAStrictlyNewerSave() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let initial = Self.opaque()
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueRecords: [initial], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let deletion = SyncOpaqueDeletion(key: initial.key, serverDate: replica.captures.at(1))
        let removed = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueDeletions: [deletion], fetch: removed, generation: replica.generation)
        _ = try await replica.sync.settleFetch(removed, everyZoneSucceeded: true, generation: replica.generation)

        let newerPayload = Data("A strictly newer synthetic opaque record".utf8)
        for minute in [0.0, 1.0, 2.0] {
            let replay = SyncFetchedOpaqueRecord(
                key: initial.key, payload: newerPayload, systemFields: initial.systemFields,
                serverDate: replica.captures.at(minute))
            let later = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
            _ = try await replica.sync.applyFetchedBatch(
                [], opaqueRecords: [replay], fetch: later, generation: replica.generation)
            _ = try await replica.sync.settleFetch(later, everyZoneSucceeded: true, generation: replica.generation)
            let loaded = try await replica.sync.opaqueRecord(initial.key, generation: replica.generation)
            #expect(loaded?.payload == (minute > 1 ? newerPayload : nil))
            #expect(try await replica.sync.diagnostics().pending == 0)
        }
        expectConsistent(replica.db)
    }

    @Test func pendingOpaquePayloadSurvivesAnInstallRotationAndRestoreConsent() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make(), installIdentity: StoreInstallIdentity(id: UUID()))
        let record = Self.opaque()
        try await fetchOpaque(record, replica: replica)
        let replacement = UUID()
        let generation = try await replica.sync.observeZone(replacement, generation: replica.generation)
        try await replica.sync.answer(.zoneRemoved(.deleted), .upload, generation: generation)
        #expect(try await replica.sync.diagnostics().pending == 1)
        try replica.db.close()

        let reopened = try StoreDatabase.open(
            locations: replica.db.locations, role: .app, installIdentity: StoreInstallIdentity(id: UUID()))
        defer { try? reopened.close() }
        #expect(reopened.didRotateDeviceID)
        try await expectReopenedOpaque(record, in: reopened, zone: replacement, question: .restoredStore)
    }

    #if os(macOS)
        @Test func opaquePayloadSurvivesDifferentProcessKeysWhenLocalMacSigningHasNoKeychain() async throws {
            let folders = TemporaryFolders()
            defer { folders.removeAll() }
            let unavailable = KeychainInstallIdentity(
                read: { (errSecMissingEntitlement, nil) }, add: { _ in errSecSuccess })
            var firstHooks = StoreHooks()
            firstHooks.processSyncInstallID = UUID()
            let replica = try await Replica(in: folders.make(), hooks: firstHooks, installIdentity: unavailable)
            let record = Self.opaque()
            try await fetchOpaque(record, replica: replica)
            let originalScope = replica.db.syncPrivacy.partition("synthetic-first")
            try replica.db.close()

            var secondHooks = StoreHooks()
            secondHooks.processSyncInstallID = UUID()
            let reopened = try StoreDatabase.open(
                locations: replica.db.locations, role: .app, hooks: secondHooks, installIdentity: unavailable)
            defer { try? reopened.close() }
            #expect(!reopened.didRotateDeviceID)
            #expect(reopened.syncPrivacy.partition("synthetic-first") != originalScope)
            try await expectReopenedOpaque(record, in: reopened, zone: replica.zone, question: .accountChanged)
        }
    #endif

    private func fetchOpaque(_ record: SyncFetchedOpaqueRecord, replica: Replica) async throws {
        let first = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueRecords: [record], fetch: first, generation: replica.generation)
        _ = try await replica.sync.settleFetch(first, everyZoneSucceeded: true, generation: replica.generation)
    }

    private func expectReopenedOpaque(
        _ record: SyncFetchedOpaqueRecord, in db: StoreDatabase, zone: UUID, question: SyncQuestion
    ) async throws {
        let sync = SyncRepository(notes: NoteRepository(database: db))
        let account = try await sync.transitionAccount(
            "synthetic-first", environment: .development, generation: sync.beginRun())
        let generation = try await sync.observeZone(zone, generation: account)
        #expect(try await sync.question() == question)
        try await sync.answer(question, .upload, generation: generation)
        let fetch = try await sync.beginFetch(fullInventory: false, generation: generation)
        _ = try await sync.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        let send = try await sync.beginSend(generation: generation)
        let pending = try await sync.pendingOpaqueRecords(send: send, generation: generation)
        let offered = try #require(pending.first)
        #expect(pending.count == 1)
        #expect(offered.key == record.key)
        #expect(offered.payload == record.payload)
        #expect(offered.systemFields == nil)
        expectConsistent(db)
    }

}
