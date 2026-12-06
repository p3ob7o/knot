import Foundation
import GRDB
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotStore

@Suite struct SyncStoreTests {
    struct Replica {
        let db: StoreDatabase
        let notes: NoteRepository
        let sync: SyncRepository
        let captures: Captures
        let generation: SyncGeneration
        let zone: UUID

        init(
            in root: URL, hooks: StoreHooks = StoreHooks(), installIdentity: (any InstallIdentity)? = nil
        ) async throws {
            let clock = FakeClock(Captures.base)
            let ids = SeededIDGenerator(seed: 810, clock: clock)
            db = try StoreDatabase.open(
                locations: .testing(root: root), role: .app, clock: clock, ids: ids,
                hooks: hooks, installIdentity: installIdentity)
            notes = NoteRepository(database: db)
            sync = SyncRepository(notes: notes)
            captures = Captures(clock: clock, ids: ids, device: db.deviceID)
            zone = UUID()
            let started = try await sync.beginRun()
            let account = try await sync.transitionAccount(
                "synthetic-first", environment: .development, generation: started)
            generation = try await sync.observeZone(zone, generation: account)
        }

        func fetchReady() async throws {
            let fetch = try await sync.beginFetch(fullInventory: false, generation: generation)
            _ = try await sync.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        }

        func record(_ minute: Double = 0) async throws -> CaptureReceipt {
            try await notes.record(captures.typed("Synthetic note", from: minute, to: minute + 1, placement: .newNote))
        }

        func pending(_ send: UUID) async throws -> [SyncPendingRecord] {
            try await sync.nextPendingRecords(send: send, generation: generation) { _ in .include(fieldBytes: 100) }
        }

        func acknowledge(_ records: [SyncPendingRecord], send: UUID) async throws {
            try await sync.recordSentBatch(
                records.map { SyncSentRecord($0, outcome: .saved(systemFields: Data([1]), serverDate: Captures.base)) },
                send: send, generation: generation)
        }

        func incoming(_ value: SyncValue, minute: Double = 0, revision: UInt8 = 1) -> SyncFetchedRecord {
            SyncFetchedRecord(value: value, systemFields: Data([revision]), serverDate: captures.at(minute))
        }

        func segment(in note: NoteID) throws -> Segment {
            try Segment(
                id: captures.ids.make(), noteID: note, kind: .typed, origin: .cli, startedAt: Captures.base,
                endedAt: Captures.base, text: "Remote synthetic text", textOrigin: .typed, state: .typed(.ready))
        }
    }

    @Test(arguments: [false, true])
    func storeMetadataReportsLastSyncOfTheSignedInPartition(switchEnvironment: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        defer { try? replica.db.close() }
        let initial = try await replica.notes.storeMetadata()
        #expect(initial.schemaVersion == StoreSchema.currentVersion)
        #expect(initial.deviceID == replica.db.deviceID)
        #expect(initial.lastSyncedAt == nil)

        try await replica.fetchReady()
        #expect(try await replica.notes.storeMetadata().lastSyncedAt == Captures.base)

        let signedOut = try await replica.sync.transitionAccount(
            nil, environment: .development, generation: replica.generation)
        #expect(try await replica.notes.storeMetadata().lastSyncedAt == nil)
        #expect(try await replica.sync.hasBoundAccount())

        let signedIn = try await replica.sync.transitionAccount(
            "synthetic-first", environment: .development, generation: signedOut)
        #expect(try await replica.notes.storeMetadata().lastSyncedAt == Captures.base)

        _ = try await replica.sync.transitionAccount(
            switchEnvironment ? "synthetic-first" : "synthetic-second",
            environment: switchEnvironment ? .production : .development, generation: signedIn)
        #expect(try await replica.notes.storeMetadata().lastSyncedAt == nil)
    }

    @Test func openToolReadsDeviceIDRotatedByTheApp() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make(), installIdentity: StoreInstallIdentity(id: UUID()))
        defer { try? replica.db.close() }
        try await replica.fetchReady()
        let locations = replica.db.locations
        let tool = try StoreDatabase.open(locations: locations, role: .tool, toolAccessCheck: { true })
        defer { try? tool.close() }
        let notes = NoteRepository(database: tool)
        let original = try await notes.storeMetadata()
        #expect(original.deviceID == replica.db.deviceID)
        #expect(original.lastSyncedAt == Captures.base)
        try replica.db.close()

        let app = try StoreDatabase.open(
            locations: locations, role: .app, installIdentity: StoreInstallIdentity(id: UUID()))
        defer { try? app.close() }
        #expect(app.didRotateDeviceID)
        let rotated = try await notes.storeMetadata()
        #expect(rotated.deviceID == app.deviceID)
        #expect(rotated.deviceID != original.deviceID)
        #expect(rotated.lastSyncedAt == nil)
    }

    @Test func replayKeepsCursorQueueAndProvenanceStable() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let id: NoteID = replica.captures.ids.make()
        let segment = try replica.segment(in: id)
        let records = [
            replica.incoming(.note(Note(id: id, createdAt: Captures.base))),
            replica.incoming(.segment(segment, assetUpload: nil)),
        ]
        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        #expect(try await replica.sync.applyFetchedBatch(records, fetch: fetch, generation: replica.generation).isEmpty)
        let applied = try await replica.notes.cursor()
        #expect(applied.counter > 0)
        #expect(try await replica.sync.engineState(generation: replica.generation) == nil)
        #expect(try await replica.sync.applyFetchedBatch(records, fetch: fetch, generation: replica.generation).isEmpty)
        #expect(try await replica.notes.cursor() == applied)
        try await replica.sync.saveEngineState(Data([4, 5]), generation: replica.generation)
        #expect(try await replica.sync.engineState(generation: replica.generation) == Data([4, 5]))
        #expect(try await replica.sync.diagnostics().pending == 0)
        #expect(try await replica.sync.diagnostics().synced == 2)
        #expect(try await replica.notes.search("remote", limit: 10) == [id])
        expectConsistent(replica.db)
    }

    @Test func acknowledgementsMatchTheVersionAndOnlyAcceptedRecordsAreHandedOut() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let first = try await replica.sync.nextPendingRecords(
            send: send, generation: replica.generation, kinds: [.note], byteBudget: 100
        ) { _ in .include(fieldBytes: 101) }
        let sent = try #require(first.first)
        #expect(first.count == 1)
        #expect(sent.key == SyncRecordKey(.note, receipt.noteID.description))
        let skipped = try await replica.sync.nextPendingRecords(
            send: send, generation: replica.generation
        ) { _ in .skip }
        #expect(skipped.isEmpty)
        let later = try await replica.pending(send)
        #expect(later.map(\.key.kind) == [.segment])
        _ = try await replica.notes.setTitle("New synthetic title", of: receipt.noteID, ifRevision: nil)
        try await replica.acknowledge([sent] + later, send: send)
        #expect(try await replica.sync.diagnostics().pending == 1)
        #expect(try await replica.pending(send).isEmpty)
        try await replica.sync.endSend(send, generation: replica.generation)
        let retry = try await replica.sync.beginSend(generation: replica.generation)
        let remaining = try await replica.pending(retry)
        #expect(remaining.map(\.key) == [sent.key])
        #expect(remaining.first?.version != sent.version)
        #expect(remaining.first?.systemFields == Data([1]))
        try await replica.acknowledge(remaining, send: retry)
        #expect(try await replica.sync.diagnostics().pending == 0)
    }

    @Test func oversizeRecordsAreIsolatedAndAnEditMakesANewVersionEligible() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let picked = try await replica.sync.nextPendingRecords(send: send, generation: replica.generation) {
            $0.key.kind == .note ? .recordTooLarge : .include(fieldBytes: 100)
        }
        #expect(picked.map(\.key.kind) == [.segment])
        #expect(try await replica.sync.diagnostics().recordTooLarge == 1)
        try await replica.sync.isolateOversize(try #require(picked.first), generation: replica.generation)
        #expect(try await replica.sync.diagnostics().recordTooLarge == 2)
        try await replica.sync.endSend(send, generation: replica.generation)
        _ = try await replica.notes.setTitle("New title", of: receipt.noteID, ifRevision: nil)
        let newSend = try await replica.sync.beginSend(generation: replica.generation)
        #expect(try await replica.pending(newSend).map(\.key.kind) == [.note])
        #expect(try await replica.sync.diagnostics().recordTooLarge == 1)
    }

    @Test func staleStopAndAccountCallbacksCannotAccessAnyOfTheSixOperations() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        _ = try await replica.record()
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let record = try #require(await replica.pending(send).first)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        try await replica.sync.stop(replica.generation)
        let resumed = try await replica.sync.beginRun()
        let switched = try await replica.sync.transitionAccount(
            "synthetic-second", environment: .production, generation: resumed)
        for stale in [replica.generation, resumed] {
            await expectFailure(.cancelled) { try await replica.sync.saveEngineState(Data(), generation: stale) }
            await expectFailure(.cancelled) {
                try await replica.sync.applyFetchedBatch([], fetch: fetch, generation: stale)
            }
            await expectFailure(.cancelled) {
                try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: stale)
            }
            await expectFailure(.cancelled) {
                try await replica.sync.nextPendingRecords(send: send, generation: stale) { _ in .skip }
            }
            await expectFailure(.cancelled) {
                try await replica.sync.recordSentBatch([], send: send, generation: stale)
            }
            await expectFailure(.cancelled) { try await replica.sync.isolateOversize(record, generation: stale) }
        }
        #expect(try await replica.sync.question() == .accountChanged)
        #expect(try await replica.sync.engineState(generation: switched) == nil)
    }

    @Test func orphansWaitForSuccessfulFetchAndQueueTheDerivedNoteAndSegment() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let missing: NoteID = replica.captures.ids.make()
        let segment = try replica.segment(in: missing)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.segment(segment, assetUpload: nil))], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: false, generation: replica.generation)
        #expect(try await replica.notes.segment(segment.id) == nil)
        #expect(try await replica.sync.diagnostics().pending == 0)
        let queued = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        let derived = NoteID.successor(ofDeleted: missing)
        #expect(queued == [SyncRecordKey(.note, derived.description), SyncRecordKey(.segment, segment.id.description)])
        #expect(try await replica.notes.segment(segment.id)?.segment.noteID == derived)
        #expect(try await replica.sync.diagnostics().pending == 2)
        expectConsistent(replica.db)
    }

    @Test func concurrentEditsQueueOneTextOnlyConflictCopy() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let note: NoteID = replica.captures.ids.make()
        var segment = try replica.segment(in: note)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [
                replica.incoming(.note(Note(id: note, createdAt: Captures.base))),
                replica.incoming(.segment(segment, assetUpload: nil)),
            ], fetch: fetch, generation: replica.generation)
        _ = try await replica.notes.replaceText(
            TextReplacement(segment: segment.id, text: "Local synthetic edit", origin: .edited, writer: .app))
        try segment.replaceText("Remote synthetic edit", origin: .edited)
        let change = replica.incoming(.segment(segment, assetUpload: nil), minute: 1, revision: 2)
        let queued = try await replica.sync.applyFetchedBatch([change], fetch: fetch, generation: replica.generation)
        #expect(queued.count == 1)
        let stored = try #require(await replica.notes.note(note))
        let copy = try #require(stored.segments.first { $0.conflictOf == segment.id })
        #expect(queued == [SyncRecordKey(.segment, copy.id.description)])
        #expect(copy.assetID == nil)
        #expect(copy.text == "Local synthetic edit")
        #expect(try await replica.notes.segment(segment.id)?.segment.text == "Remote synthetic edit")
        #expect(
            try await replica.sync.applyFetchedBatch([change], fetch: fetch, generation: replica.generation).isEmpty)
        #expect(try await replica.notes.note(note)?.segments.count == 2)
        expectConsistent(replica.db)
    }

    @Test func syncedDeletionWaitsForServerTimeEvenWithAFastLocalClock() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let id: NoteID = replica.captures.ids.make()
        let segment = try replica.segment(in: id)
        let created = Captures.base
        let deleted = created.addingTimeInterval(60)
        let note = Note(id: id, createdAt: created)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [
                replica.incoming(.note(note)),
                replica.incoming(.segment(segment, assetUpload: nil)),
            ], fetch: fetch, generation: replica.generation)
        let gone = Note(id: id, createdAt: created, deletedAt: deleted)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(gone), minute: 2, revision: 3)], fetch: fetch, generation: replica.generation)
        #expect(try await replica.notes.note(id)?.note.deletedAt == nil)
        _ = try await replica.sync.settleFetch(
            fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.note(id)?.note.deletedAt == deleted)
        replica.captures.clock.advance(by: 40 * 86_400)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.note(id) != nil)
        let another = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.setting(.appendWindow, value: "10"), minute: 31 * 24 * 60)],
            fetch: another, generation: replica.generation)
        _ = try await replica.sync.settleFetch(another, everyZoneSucceeded: true, generation: replica.generation)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.note(id) == nil)
    }

    @Test func softAndHardDeletesAcrossBatchesWaitForSuccessfulSettlement() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let soft = try await replica.record()
        let hard = try await replica.record(2)
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(send), send: send)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        var deleted = try #require(await replica.notes.note(soft.noteID)?.note)
        deleted.deletedAt = replica.captures.at(4)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 5)], fetch: fetch, generation: replica.generation)
        let deletion = SyncRemoteDeletion(
            key: SyncRecordKey(.note, hard.noteID.description), serverDate: replica.captures.at(5))
        _ = try await replica.sync.applyFetchedBatch(
            [], deletions: [deletion], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: false, generation: replica.generation)
        #expect(try await replica.notes.stream(after: nil, limit: 10).notes.count == 2)
        #expect(try await replica.sync.question() == nil)

        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.stream(after: nil, limit: 10).notes.isEmpty)
        #expect(try await replica.notes.note(soft.noteID)?.note.deletedAt == deleted.deletedAt)
        #expect(try await replica.notes.note(hard.noteID)?.note.deletedAt == deletion.serverDate)
        #expect(try await replica.sync.question() == nil)
        #expect(try await replica.sync.diagnostics().pending == 0)
        expectConsistent(replica.db)
    }

    enum LegacyPause: CaseIterable {
        case matchingFetch, missingFetch, changedZone, inventory, edited
    }

    @Test(arguments: LegacyPause.allCases)
    func legacyLargeDeleteClearsQuestionAndSettlesOnlyMatchingStaging(scenario: LegacyPause) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let soft = try await replica.record()
        let hard = try await replica.record(2)
        let edited = try #require(hard.segmentIDs.first)
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(send), send: send)

        let fetch = try await replica.sync.beginFetch(
            fullInventory: scenario == .inventory, generation: replica.generation)
        let date = replica.captures.at(4)
        var deleted = try #require(await replica.notes.note(soft.noteID)?.note)
        deleted.deletedAt = date
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 5)], fetch: fetch, generation: replica.generation)
        if scenario == .inventory {
            let segmentID = try #require(soft.segmentIDs.first)
            let live = try #require(await replica.notes.segment(segmentID)?.segment)
            _ = try await replica.sync.applyFetchedBatch(
                [replica.incoming(.segment(live, assetUpload: nil), minute: 5)], fetch: fetch,
                generation: replica.generation)
        }
        let hardKeys = [SyncRecordKey(.note, hard.noteID.description), SyncRecordKey(.segment, edited.description)]
        if scenario != .inventory {
            _ = try await replica.sync.applyFetchedBatch(
                [], deletions: hardKeys.map { SyncRemoteDeletion(key: $0, serverDate: date) },
                fetch: fetch, generation: replica.generation)
        }
        let token = Data([1, 2, 3])
        try await replica.sync.saveEngineState(token, generation: replica.generation)
        try await stageLegacyLargeDelete(
            .largeDelete(notes: 2, ofTotal: 2), fetch: fetch, using: replica.sync, generation: replica.generation)

        if scenario == .missingFetch {
            try await replica.db.pool.write { db in
                try db.execute(sql: "UPDATE sync_control SET fetch_id = NULL WHERE singleton = 1")
            }
        }
        if scenario == .edited {
            replica.captures.clock.advance(by: 6 * 60)
            _ = try await replica.notes.replaceText(
                TextReplacement(segment: edited, text: "Local synthetic edit", origin: .edited, writer: .app))
            #expect(try await replica.sync.diagnostics().pending > 0)
        }

        let generation = try await replica.sync.beginRun()
        let zone = scenario == .changedZone ? UUID() : replica.zone
        let scope = (account: "synthetic-first", environment: SyncEnvironment.development, zone: zone)
        let applied = scenario != .changedZone && scenario != .missingFetch
        let recovery = try #require(await replica.sync.recoverLargeDelete(in: scope, generation: generation))
        #expect(recovery.held == 3)
        #expect(recovery.applied == applied)
        #expect(try await replica.sync.question() == nil)
        #expect(try await replica.sync.diagnostics().pending == 0)
        #expect(
            try await replica.sync.engineState(generation: generation)
                == (applied && scenario != .inventory ? token : nil))
        #expect(try await replica.notes.note(soft.noteID)?.note.deletedAt == (applied ? date : nil))
        let hardDate = scenario == .inventory ? replica.captures.at(5) : date
        #expect(try await replica.notes.note(hard.noteID)?.note.deletedAt == (applied ? hardDate : nil))
        #expect(try await replica.notes.segment(edited)?.deletedAt == (applied ? hardDate : nil))
        if scenario == .edited {
            #expect(try await replica.notes.segment(edited)?.segment.text == "Local synthetic edit")
        }
        #expect(
            try await replica.db.pool.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_held") } == 0)
        let cursor = try await replica.notes.cursor()
        #expect(try await replica.sync.recoverLargeDelete(in: scope, generation: generation) == nil)
        #expect(try await replica.notes.cursor() == cursor)
        #expect(try await replica.sync.diagnostics().pending == 0)
        expectConsistent(replica.db)
    }

    @Test func fullInventoryOnlyDeletesPreviouslySyncedRecordsFromTheMatchingZone() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let gone = try await replica.record()
        let alsoGone = try await replica.record(6)
        let present = try await replica.record(12)
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let records = try await replica.pending(send)
        try await replica.acknowledge(records, send: send)
        let neverSent = try await replica.record(24)
        let afterAbsence = replica.captures.at(31 * 24 * 60)
        #expect(try await replica.sync.needsInventory(at: afterAbsence, generation: replica.generation))
        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        let presentIDs = Set([present.noteID.description] + present.segmentIDs.map(\.description))
        for pending in records where presentIDs.contains(pending.key.id) {
            let value = try #require(pending.value)
            let fetched = SyncFetchedRecord(value: value, systemFields: Data([2]), serverDate: afterAbsence)
            _ = try await replica.sync.applyFetchedBatch([fetched], fetch: fetch, generation: replica.generation)
        }
        _ = try await replica.sync.settleFetch(
            fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.sync.question() == nil)
        #expect(try await replica.notes.note(gone.noteID)?.note.deletedAt != nil)
        #expect(try await replica.notes.note(alsoGone.noteID)?.note.deletedAt != nil)
        #expect(try await replica.notes.note(present.noteID)?.note.deletedAt == nil)
        #expect(try await replica.notes.note(neverSent.noteID)?.note.deletedAt == nil)
        _ = try await replica.sync.observeZone(UUID(), generation: replica.generation)
        #expect(try await replica.sync.question() == .zoneRemoved(.deleted))
        #expect(try await replica.notes.note(present.noteID)?.note.deletedAt == nil)
        expectConsistent(replica.db)
    }
}
