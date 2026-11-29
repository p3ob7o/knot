import Foundation
import GRDB
import KnotCore
import KnotTestSupport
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
}
