import CloudKit
import Foundation
import GRDB
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotStore
@testable import KnotSync

@Suite struct SyncRecoveryTests {
    /// zone-removed-from-icloud
    @Test("zone-removed-from-icloud", .tags(.named))
    func removedZone() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let receipt = try await a.capture("Saved before removal")
        try await a.sync()
        await sim.cloud.removeStream(ReplicaSimulation.development, reason: .purged)

        try await a.sync()
        #expect(await a.status() == .paused(.zoneRemoved(.purged)))
        #expect(try await a.notes.note(receipt.noteID)?.isShown == true)
        await a.core.answer(.zoneRemoved(.purged), .keepPaused)
        await a.core.stop()
        await a.core.start()
        #expect(await a.status() == .paused(.zoneRemoved(.purged)))
        #expect(await sim.cloud.records(in: ReplicaSimulation.development).isEmpty)
    }

    /// fetched-change-leaves-nothing-pending
    @Test("fetched-change-leaves-nothing-pending", .tags(.named))
    func remoteChangesDoNotEcho() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let receipt = try await a.capture("Synthetic remote note")
        try await a.sync()
        let beforeFetch = try await b.notes.cursor()
        await b.transport.afterNextFetchBatch { () throws(KnotError) in
            let diagnostics = try await b.store.sync.diagnostics()
            #expect(diagnostics.pending == 0)
            #expect(!LiveSyncEngine.shouldWakeForStoreChange(diagnostics))
        }
        try await b.sync()
        #expect(try await b.notes.cursor().counter > beforeFetch.counter)
        #expect(try await b.notes.note(receipt.noteID)?.isShown == true)
        #expect(await b.transport.operations() == [.fetch(inventory: true)])
        #expect(try await b.store.sync.diagnostics().pending == 0)
    }

    @Test func aDraftCheckpointWakesSyncOnlyOnceFinalizedEvenBeforeZoneBinding() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let repository = replica.store.sync
        let draft = NewCapture(
            id: replica.ids.make(), kind: .typed,
            origin: CaptureOrigin(source: .device(replica.store.database.deviceID), surface: .app),
            launchID: replica.ids.make(), placement: .newNote, startedAt: replica.clock.now(),
            body: .text("Synthetic draft"), revision: 1)
        let receipt = try await replica.notes.record(draft)
        let segment = try #require(receipt.segmentIDs.first)
        let beforeCheckpoint = try await replica.notes.cursor()
        let text = "Synthetic draft checkpoint"
        _ = try await replica.notes.checkpoint(CaptureCheckpoint(captureID: draft.id, text: text, revision: 2))
        #expect(try await replica.notes.segment(segment)?.segment.state == .typed(.draft))
        #expect(try await replica.notes.cursor().counter > beforeCheckpoint.counter)
        let draftDiagnostics = try await repository.diagnostics()
        #expect(draftDiagnostics.pending == 0)
        #expect(!LiveSyncEngine.shouldWakeForStoreChange(draftDiagnostics))

        _ = try await replica.notes.end(
            CaptureEnd(captureID: draft.id, endedAt: replica.clock.now(), outcome: .stored(.text(text)), revision: 3))
        #expect(try await repository.sendableWorkCount() == 0)
        let finalizedDiagnostics = try await repository.diagnostics()
        #expect(finalizedDiagnostics.pending > 0)
        #expect(LiveSyncEngine.shouldWakeForStoreChange(finalizedDiagnostics))
    }

    @Test func isolatedOversizeAloneDoesNotWakeSync() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let receipt = try await replica.capture("Synthetic record that the transport rejects as oversized")
        let segment = try #require(receipt.segmentIDs.first)
        await replica.transport.rejectOversized(WireAddress(.segment, segment.description))
        try await replica.sync()

        let repository = replica.store.sync
        let isolated = try await repository.diagnostics()
        #expect(isolated.pending == 1)
        #expect(isolated.recordTooLarge == isolated.pending)
        #expect(!LiveSyncEngine.shouldWakeForStoreChange(isolated))

        _ = try await replica.capture("Synthetic sendable record")
        let mixed = try await repository.diagnostics()
        #expect(mixed.recordTooLarge == isolated.recordTooLarge)
        #expect(mixed.pending > mixed.recordTooLarge)
        #expect(LiveSyncEngine.shouldWakeForStoreChange(mixed))
    }

    @Test func aDueAttachmentRemovalStillWakesSyncWhenChangeLogIsEmpty() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let id: CaptureID = replica.ids.make()
        let assetID: AssetID = replica.ids.make()
        let file = try await replica.store.assets.place(Data([0x22, 0x33]), as: assetID, kind: .audio)
        let asset = Asset(
            id: assetID, segmentID: SegmentID(id), kind: .audio, byteCount: file.byteCount, sha256: file.sha256)
        _ = try await replica.notes.record(
            NewCapture(
                id: id, kind: .voice, origin: .init(source: .device(replica.store.database.deviceID), surface: .app),
                launchID: replica.ids.make(), placement: .newNote, startedAt: replica.clock.now(),
                endedAt: replica.clock.now(), body: .file(asset, duration: .seconds(1)), revision: 1))
        try await replica.sync()
        let generation = try await replica.fence()
        let repository = replica.store.sync
        try await repository.beginAttachmentUpload(asset, generation: generation)
        try await replica.edit(asset.segmentID, "Retain synthetic transcript")
        _ = try await replica.notes.removeRecording(of: asset.segmentID)
        // Acknowledge the edited segment without removing the orphaned attachment in iCloud,
        // reproducing a recording removal right after a pass scanned for removals.
        let send = try await repository.beginSend(generation: generation)
        let pending = try await repository.nextPendingRecords(send: send, generation: generation) { _ in
            .include(fieldBytes: 0)
        }
        try await repository.recordSentBatch(
            pending.map {
                SyncSentRecord($0, outcome: .saved(systemFields: Data([1]), serverDate: replica.clock.now()))
            },
            send: send, generation: generation)
        try await repository.endSend(send, generation: generation)

        #expect(try await repository.diagnostics().pending == 0)
        #expect(try await repository.pendingAttachmentRemovals(generation: generation) == [assetID])
        #expect(await LiveSyncEngine.shouldWakeForStoreChange(repository: repository, generation: { generation }))

        try await repository.finishAttachmentRemoval(assetID, cloudRecordMissing: false, generation: generation)
        #expect(try await repository.pendingAttachmentRemovals(generation: generation).isEmpty)
        #expect(!(await LiveSyncEngine.shouldWakeForStoreChange(repository: repository, generation: { generation })))
    }

    /// segment-record-arrives-before-its-note
    @Test("segment-record-arrives-before-its-note", .tags(.named))
    func keepsWaitingAcrossAZoneFailure() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let receipt = try await a.capture("Segment arrives first")
        let segment = try #require(receipt.segmentIDs.first)
        try await a.sync()
        await b.transport.afterNextFetchBatch { () throws(KnotError) in
            #expect(try await b.notes.segment(segment) == nil)
            throw .syncTransient
        }
        try await fails(.syncTransient) { try await b.sync() }
        #expect(try await b.notes.note(NoteID.successor(ofDeleted: receipt.noteID)) == nil)
        try await b.sync()
        #expect(try await b.notes.segment(segment)?.noteID == receipt.noteID)
    }

    /// kill-between-batch-and-engine-state
    @Test("kill-between-batch-and-engine-state", .tags(.named))
    func restartsAfterBatchBeforeState() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let install = FakeInstallIdentity()
        let b = try sim.replica(1, install: install)
        try await a.sync()
        try await b.sync()
        let receipt = try await a.capture("Committed before the token")
        try await a.sync()
        let prior = try #require(try await b.store.sync.engineState(generation: b.fence()))
        await b.transport.afterNextFetchBatch { () throws(KnotError) in
            // The segment arrives first. Interrupt after retaining the next record, its parent.
            await b.transport.afterNextFetchBatch { () throws(KnotError) in throw .syncTransient }
        }
        try await fails(.syncTransient) { try await b.sync() }
        #expect(try await b.store.sync.engineState(generation: b.fence()) == prior)
        #expect(try await b.notes.note(receipt.noteID)?.isShown == true)
        let cursor = try await b.notes.cursor()
        // Drop the first engine without stopping it and reopen its durable state.
        try b.store.database.close()
        let restarted = try sim.replica(1, install: install)
        try await restarted.sync()
        #expect(await restarted.transport.fetchTokens() == [prior])
        #expect(try await restarted.store.sync.engineState(generation: restarted.fence()) != prior)
        #expect(try await restarted.notes.cursor() == cursor)
        #expect(try await restarted.store.sync.diagnostics().pending == 0)
    }

    /// store-restored-from-older-copy
    @Test("store-restored-from-older-copy", .tags(.named))
    func olderCopyRequiresConsentAndFreshFetch() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let install = FakeInstallIdentity()
        let old = try sim.replica(0, install: install)
        let other = try sim.replica(1)
        let receipt = try await old.capture("Text in the backup")
        let segment = try #require(receipt.segmentIDs.first)
        try await sim.converge([old, other])
        let device = old.store.database.deviceID
        let cursor = try await old.notes.cursor()
        let backup = sim.root.appending(path: "backup.sqlite")
        try old.store.database.writeCopy(to: backup)
        try await other.edit(segment, "An edit made after the backup")
        try await other.sync()
        try old.store.database.close()

        let locations = old.store.database.locations
        let report = try StoreCopies.restore(backup, at: locations, clock: old.clock, ids: old.ids)
        install.moveToAnotherDevice()
        let restored = try sim.replica(2, install: install, in: sim.root.appending(path: "replica-0"))
        #expect(restored.store.database.deviceID != device)
        #expect(restored.store.database.storeID == report.storeID)
        #expect(restored.store.database.generation == report.generation)
        try await fails(.cursorForeign) { _ = try await restored.notes.changes(after: cursor, limit: 10) }
        await restored.core.start()
        #expect(await restored.status() == .paused(.restoredStore))
        try await restored.core.syncNow()
        #expect(await restored.transport.operations().isEmpty)
        #expect(try await restored.store.sync.engineState(generation: restored.fence()) == nil)
        await restored.core.answer(.restoredStore, .upload)
        try await restored.sync()
        #expect(try await restored.notes.segment(segment)?.text == "An edit made after the backup")
        #expect(await restored.transport.operations().first == .fetch(inventory: true))
    }

    /// change-of-account-with-uploads-pending
    @Test("change-of-account-with-uploads-pending", .tags(.named))
    func accountSwitchKeepsQueueAndRejectsOldFence() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        try await a.sync()
        let previous = try await a.fence()
        let receipt = try await a.capture("Only upload after permission")
        let next = SyncDestination(account: "synthetic-other", environment: .development)
        await a.transport.changeDestination(next)
        try await a.sync()
        #expect(await a.status() == .paused(.accountChanged))
        #expect(try await a.store.sync.diagnostics().pending == 2)
        try await fails(.cancelled) {
            try await a.store.sync.saveEngineState(Data([5]), generation: previous)
        }
        await a.core.stop()
        await a.core.start()
        #expect(await a.status() == .paused(.accountChanged))
        #expect(await sim.cloud.records(in: next).isEmpty)
        await a.core.answer(.accountChanged, .upload)
        try await a.sync()
        #expect(await sim.cloud.records(in: next)[WireAddress(.note, receipt.noteID.description)] != nil)
    }

    /// replica-stays-away-thirty-one-days
    @Test("replica-stays-away-thirty-one-days", .tags(.named))
    func freshInventoryDistinguishesAcknowledgedAndUnsent() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let old = try await a.capture("The server later purged this")
        try await sim.converge([a, b])
        let oldSegment = try #require(old.segmentIDs.first)
        let purged = [WireAddress(.note, old.noteID.description), WireAddress(.segment, oldSegment.description)]
        let destination = ReplicaSimulation.development
        await sim.cloud.advance(days: 31)
        a.clock.advance(by: 31 * 86_400)
        b.clock.advance(by: 31 * 86_400)
        await sim.cloud.purge(purged, in: destination, keepHistory: false)
        try await a.sync()
        #expect(try await b.notes.note(old.noteID)?.note.closedAt == nil)
        let new = try await b.capture("A new note made while offline")
        #expect(try await b.notes.note(old.noteID)?.note.closedAt != nil)
        #expect(try await b.store.sync.diagnostics().pending == 3)
        let before = await b.transport.operations().count
        try await b.sync()
        #expect(Array(await b.transport.operations().dropFirst(before)) == [.fetch(inventory: true), .send(2)])
        #expect(try await b.notes.note(old.noteID)?.note.deletedAt != nil)
        #expect(try await b.notes.note(new.noteID)?.isShown == true)
        let remote = await sim.cloud.records(in: destination)
        #expect(purged.allSatisfy { remote[$0] == nil })
        #expect(remote[WireAddress(.note, new.noteID.description)] != nil)
        try await sim.converge([a, b])
        try await sim.checkInvariants([a, b], excludingPurged: Set(purged))
    }

    @Test func unknownItemRecoversOnSameStreamBeforeSendingUnsentCapture() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let b = try sim.replica(1)
        let destination = ReplicaSimulation.development
        let old = try await a.capture("Acknowledged before the server purge")
        let segment = try #require(old.segmentIDs.first)
        try await sim.converge([a, b])
        let identity = await sim.cloud.observe(destination)
        let purged = [WireAddress(.note, old.noteID.description), WireAddress(.segment, segment.description)]
        await sim.cloud.purge(purged, in: destination, keepHistory: false)
        try await b.edit(segment, "Offline edit to the acknowledged segment")
        await b.transport.afterNextSend { () throws(KnotError) in
            b.clock.advance(by: 1)
            _ = try await b.capture("Capture committed before recovery inventory")
        }
        let before = await b.transport.operations().count
        try await b.sync()
        #expect(
            Array(await b.transport.operations().dropFirst(before)) == [
                .fetch(inventory: false), .send(1), .fetch(inventory: true), .send(2),
            ])
        #expect(await sim.cloud.observe(destination) == identity)
        #expect(try await b.store.sync.diagnostics().pending == 0)
        #expect(try await b.notes.segment(segment)?.deletedAt != nil)
        let remote = await sim.cloud.records(in: destination)
        #expect(purged.allSatisfy { remote[$0] == nil })
        #expect(
            remote.values.contains {
                $0.record.fields["text"] == .encryptedString("Capture committed before recovery inventory")
            })
        // The other replica was also offline across the purge's missing history.
        a.clock.advance(by: 31 * 86_400)
        try await sim.converge([a, b])
        try await sim.checkInvariants([a, b], excludingPurged: Set(purged))
    }

    @Test(arguments: [2, 3])
    func wholeFetchAppliesMostNoteDeletions(replicaCount: Int) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let sink = SyncReportingTests.Sink()
        let replicas = try (0..<replicaCount).map { try sim.replica($0, log: KnotLog(.sync, sink: sink)) }
        let source = try #require(replicas.first)
        let first = try await source.capture("First")
        let second = try await source.capture("Second")
        let kept = try await source.capture("Kept")
        try await sim.converge(replicas)
        _ = try await source.notes.delete(.note(first.noteID))
        _ = try await source.notes.delete(.note(second.noteID))

        try await sim.converge(replicas)
        for replica in replicas {
            #expect(try await replica.notes.stream(after: nil, limit: 10).notes.map(\.note.id) == [kept.noteID])
        }
        #expect(sink.records.allSatisfy { !$0.event.hasPrefix("sync_status state=paused") })
        try await sim.checkInvariants(replicas)
    }

    @Test func inventoryAfterLongAbsenceAppliesMissingKnownAndOpaqueRecordsAcrossRestart() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let install = FakeInstallIdentity()
        let replica = try sim.replica(0, install: install)
        let destination = ReplicaSimulation.development
        let first = try await replica.capture("First purged note")
        let second = try await replica.capture("Second purged note")
        let opaque = WireRecord(
            address: WireAddress(zone: .stream, kind: "Future", name: "purged-record"),
            fields: ["value": .data(Data([1, 2, 3]))])
        await sim.cloud.insert(opaque, in: destination)
        try await replica.sync()
        let notes = [first, second].map { WireAddress(.note, $0.noteID.description) }
        let segments = [first, second].flatMap { $0.segmentIDs.map { WireAddress(.segment, $0.description) } }
        await replica.core.stop()
        try replica.store.database.close()
        await sim.cloud.advance(days: 31)
        await sim.cloud.purge(notes + segments + [opaque.address], in: destination, keepHistory: false)

        let reopened = try sim.replica(0, install: install)
        reopened.clock.advance(by: 31 * 86_400)
        try await reopened.sync()
        #expect(await reopened.transport.operations() == [.fetch(inventory: true)])
        #expect(try await reopened.notes.stream(after: nil, limit: 10).notes.isEmpty)
        #expect(try await reopened.store.sync.question() == nil)
        #expect(try await reopened.store.sync.diagnostics().pending == 0)
        #expect(
            try await reopened.store.sync.opaqueRecord(opaque.address.opaqueKey, generation: reopened.fence()) == nil)
        try await sim.checkInvariants([reopened], excludingPurged: Set(notes + segments))
    }

    enum LegacyPause: CaseIterable {
        case matchingFetch, missingFetch, inventory, offline
    }

    @Test(arguments: LegacyPause.allCases)
    func legacyLargeDeleteRecoveryConvergesOnFirstReachablePass(scenario: LegacyPause) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let source = try sim.replica(0)
        let sink = SyncReportingTests.Sink()
        let replica = try sim.replica(1, log: KnotLog(.sync, sink: sink))
        let first = try await source.capture("First purged note")
        let second = try await source.capture("Second purged note")
        _ = try await source.capture("Kept note")
        try await sim.converge([source, replica])

        let purged = [first, second].flatMap { receipt in
            [WireAddress(.note, receipt.noteID.description)]
                + receipt.segmentIDs.map { WireAddress(.segment, $0.description) }
        }
        let destination = ReplicaSimulation.development
        await sim.cloud.advance(days: 1)
        await sim.cloud.purge(purged, in: destination, keepHistory: true)
        let sync = replica.store.sync
        let held = try await stageLegacyPause(
            on: replica, cloud: sim.cloud, inventory: scenario == .inventory, totalNotes: 3)

        await replica.core.stop()
        try await source.sync()
        if scenario == .missingFetch {
            _ = try await replica.notes.write { tx in
                try tx.db.execute(sql: "UPDATE sync_control SET fetch_id = NULL WHERE singleton = 1")
                return .commit(())
            }
        }
        let reads = await replica.transport.scopeReads
        await replica.core.start()
        guard case .idle = await replica.status() else {
            Issue.record("Expected an idle startup before recovery")
            return
        }
        #expect(await replica.transport.scopeReads == reads)
        #expect(try await sync.question() == .largeDelete(notes: 2, ofTotal: 3))
        #expect(try await replica.notes.stream(after: nil, limit: 10).notes.count == 3)
        if scenario == .offline {
            await replica.transport.failNextDestination(.syncTransient)
            await #expect(throws: KnotError.syncTransient) { try await replica.core.syncNow() }
            #expect(await replica.status() == .waiting(until: nil))
            #expect(try await sync.question() == .largeDelete(notes: 2, ofTotal: 3))
        }

        let before = await replica.transport.operations().count
        try await replica.sync()
        guard case .idle = await replica.status() else {
            Issue.record("Expected idle after the first reachable pass")
            return
        }
        #expect(try await sync.question() == nil)
        #expect(try await sync.diagnostics().pending == 0)
        let operations = Array(await replica.transport.operations().dropFirst(before))
        #expect(operations == [.fetch(inventory: scenario == .missingFetch || scenario == .inventory)])
        #expect(sink.records.allSatisfy { !$0.event.hasPrefix("sync_status state=paused") })
        let recovery = sink.records.filter { $0.event == "sync_legacy_large_delete_cleared" }
        #expect(recovery.count == 1)
        #expect(
            recovery.first?.fields == [
                .number("held_deletions", held), .flag("applied", scenario != .missingFetch),
            ])
        #expect(recovery.first?.category == .sync && recovery.first?.level == .notice)
        let visible = try await replica.notes.stream(after: nil, limit: 10).notes.map(\.note.id)
        #expect(visible == (try await source.notes.stream(after: nil, limit: 10).notes.map(\.note.id)))
        #expect(visible.count == 1)
        try await sim.checkInvariants([source, replica], excludingPurged: Set(purged))
        if scenario == .missingFetch {
            // Inventory dates its local tombstones at the verified server horizon.
            // Advance the server clock and verify raw equality after both copies purge.
            await sim.cloud.advance(days: 31)
            for device in [source, replica] { device.clock.advance(by: 32 * 86_400) }
            _ = try await source.capture("A later server modification")
            try await sim.converge([source, replica])
            for device in [source, replica] { _ = try await device.notes.purge(before: device.clock.now()) }
            try await sim.converge([source, replica])
        }
        let snapshot = try await replica.snapshot()
        #expect(snapshot == (try await source.snapshot()))
        if scenario == .missingFetch {
            #expect(purged.allSatisfy { snapshot[$0] == nil })
        }
    }

    @Test(arguments: [false, true])
    func accountEventWinsDuringLegacyRecovery(destinationAlreadyChanged: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let first = try await replica.capture("One held note")
        let second = try await replica.capture("Another held note")
        try await replica.sync()

        let old = ReplicaSimulation.development
        let new = SyncDestination(account: "synthetic-recovery-account", environment: .development)
        let purged = [first, second].flatMap { receipt in
            [WireAddress(.note, receipt.noteID.description)]
                + receipt.segmentIDs.map { WireAddress(.segment, $0.description) }
        }
        await sim.cloud.purge(purged, in: old, keepHistory: true)
        _ = try await stageLegacyPause(on: replica, cloud: sim.cloud, totalNotes: 2)
        _ = try await replica.capture("Pending while the question is open")
        let pendingBefore = try await replica.store.sync.diagnostics().pending
        #expect(pendingBefore > 0)
        await replica.core.stop()
        await replica.core.start()
        let generation = try await replica.fence()
        let before = await replica.transport.operations()

        // The callback runs inside the recovery's Stream read, before that read returns.
        await replica.transport.onNextObservation { () throws(KnotError) in
            if destinationAlreadyChanged { await replica.transport.changeDestination(new) }
            try await replica.core.pause(.accountChanged, generation: generation)
        }
        try await replica.core.syncNow()
        #expect(try await replica.store.sync.question() == .accountChanged)
        #expect(await replica.status() == .paused(.accountChanged))
        #expect(try await replica.notes.note(first.noteID)?.note.deletedAt == nil)
        #expect(try await replica.notes.note(second.noteID)?.note.deletedAt == nil)
        #expect(try await replica.store.sync.diagnostics().pending == pendingBefore)

        await replica.transport.changeDestination(new)
        try await replica.core.syncNow()
        #expect(await replica.transport.operations() == before)
        #expect(await sim.cloud.records(in: new).isEmpty)
    }

    private func stageLegacyPause(
        on replica: Replica, cloud: SimulatedCloud, inventory: Bool = false, totalNotes: Int
    ) async throws -> Int {
        let destination = ReplicaSimulation.development
        let sync = replica.store.sync
        let generation = try await replica.fence()
        let identity = try #require(try await sync.zoneIdentity(generation: generation))
        let scope = StreamScope(destination: destination, identity: identity)
        let prior = try #require(try await sync.engineState(generation: generation))
        let batch = try await cloud.fetch(WireFetch(scope: scope, state: prior), replayInventory: false)
        let fetch = try await sync.beginFetch(fullInventory: inventory, generation: generation)
        let deletions = batch.deletions.compactMap { deletion in
            deletion.address.storeKey.map { SyncRemoteDeletion(key: $0, serverDate: deletion.serverDate) }
        }
        #expect(deletions.count == 4)
        _ = try await sync.applyFetchedBatch([], deletions: deletions, fetch: fetch, generation: generation)
        try await sync.saveEngineState(batch.state, generation: generation)
        try await sync.setQuestion(.largeDelete(notes: 2, ofTotal: totalNotes), generation: generation)
        let afterCheckpoint = try await cloud.fetch(
            WireFetch(scope: scope, state: batch.state), replayInventory: false)
        #expect(afterCheckpoint.deletions.isEmpty)

        return deletions.count
    }

    @Test func operationUnknownItemFetchesFullInventoryBeforeRetrying() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        let receipt = try await replica.capture("Queued before an operation-level rejection")
        let before = await replica.transport.operations().count
        await replica.transport.failNextSend(.syncUnknownItem)
        try await replica.sync()
        #expect(
            Array(await replica.transport.operations().dropFirst(before)) == [
                .fetch(inventory: false), .send(2), .fetch(inventory: true), .send(2),
            ])
        #expect(try await replica.store.sync.diagnostics().pending == 0)
        let records = await sim.cloud.records(in: ReplicaSimulation.development)
        #expect(records[WireAddress(.note, receipt.noteID.description)] != nil)
    }

    @Test func operationUnknownItemLeavesTheUnacknowledgedTaglessDeleteInSQLite() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        let receipt = try await replica.capture("A capture purged before it uploads")
        _ = try await replica.notes.delete(.note(receipt.noteID))
        replica.clock.advance(by: 31 * 86_400)
        _ = try await replica.notes.purge(before: replica.clock.now())
        #expect(try await replica.notes.note(receipt.noteID) == nil)
        #expect(try await replica.store.sync.diagnostics().pending == 2)

        let generation = try await replica.fence()
        let zone = try #require(try await replica.store.sync.zoneIdentity(generation: generation))
        let scope = StreamScope(destination: ReplicaSimulation.development, identity: zone)
        await replica.transport.respondToNextSend(with: [.rejected(.syncUnknownItem), .interrupted(.syncUnknownItem)])
        let result = try await replica.core.send(scope, generation: generation)
        #expect(result?.error.code == KnotError.syncUnknownItem.code)
        #expect(try await replica.store.sync.diagnostics().pending == 1)
    }

    @Test(arguments: [false, true])
    func interruptedUnknownItemInventoryRestartsFromTheBeginning(opaqueOnly: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let install = FakeInstallIdentity()
        let replica = try sim.replica(0, install: install)
        let destination = ReplicaSimulation.development
        let serverReplica = try sim.replica(1)
        var opaque: WireRecord?
        if opaqueOnly {
            let record = WireRecord(
                address: WireAddress(zone: .stream, kind: "Future", name: "pending-opaque"),
                fields: ["value": .int(1)])
            opaque = record
            await sim.cloud.insert(record, in: destination)
            try await replica.sync()
            await sim.cloud.removeStream(destination, reason: .deleted)
        }
        let kept = try await serverReplica.capture("The server still holds this note")
        let segment = try #require(kept.segmentIDs.first)
        try await serverReplica.sync()
        try await replica.sync()
        if opaqueOnly {
            await replica.core.answer(.zoneRemoved(.deleted), .upload)
        } else {
            try await replica.edit(segment, "Pending edit")
        }
        await replica.transport.failNextSend(.syncUnknownItem, interruptRecovery: true)
        let before = await replica.transport.operations().count
        try await fails(.syncTransient) { try await replica.sync() }
        #expect(
            Array(await replica.transport.operations().dropFirst(before)) == [
                .fetch(inventory: opaqueOnly), .send(1), .fetch(inventory: true),
            ])
        await replica.core.stop()
        try replica.store.database.close()

        let reopened = try sim.replica(0, install: install)
        try await reopened.sync()
        #expect(await reopened.transport.operations() == [.fetch(inventory: true), .send(1)])
        #expect(try await reopened.notes.note(kept.noteID)?.isShown == true)
        let remote = await sim.cloud.records(in: destination)
        #expect(remote[WireAddress(.note, kept.noteID.description)] != nil)
        if let opaque { #expect(remote[opaque.address]?.record.fields == opaque.fields) }
        #expect(try await reopened.store.sync.diagnostics().pending == 0)
    }

    @Test func committedCancelledSendFetchesBeforeRetrying() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let receipt = try await a.capture("Committed despite cancellation")
        await a.transport.afterNextSend { () throws(KnotError) in throw .cancelled }
        try await fails(.cancelled) { try await a.sync() }
        #expect(
            await sim.cloud.records(in: ReplicaSimulation.development)[WireAddress(.note, receipt.noteID.description)]
                != nil)
        #expect(try await a.store.sync.diagnostics().pending == 2)
        try await a.sync()
        #expect(
            await a.transport.operations() == [.fetch(inventory: true), .send(2), .fetch(inventory: false), .send(2)])
        #expect(try await a.store.sync.diagnostics().pending == 0)
    }

    @Test func onlyLimitsSplitABatch() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        _ = try await a.capture("One note and one segment")
        for failure in [KnotError.syncTransient, .syncQuotaExceeded] {
            let before = await a.transport.operations().count
            await a.transport.failNextSend(failure)
            try await fails(failure) { try await a.sync() }
            #expect(Array(await a.transport.operations().dropFirst(before)).last == .send(2))
            #expect(await a.transport.operations().count == before + 2)
            #expect(try await a.store.sync.diagnostics().pending == 2)
        }
        let before = await a.transport.operations().count
        await a.transport.limitBatch(to: 1)
        try await a.sync()
        #expect(
            Array(await a.transport.operations().dropFirst(before)) == [
                .fetch(inventory: false), .send(2), .send(1), .send(1),
            ])
        _ = try await a.capture("Too large even alone")
        let pending = try await a.store.sync.diagnostics().pending
        #expect(pending >= 2)
        await a.transport.limitBatch(to: 0)
        try await a.sync()
        #expect(try await a.store.sync.diagnostics().recordTooLarge == pending)
        #expect(await a.status() == .failed(KnotError.syncLimitExceeded.code))
    }

    @Test func aFinalItemErrorDoesNotHideAnInterruptedTransientSend() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        _ = try await replica.capture("One note and one segment")
        await replica.transport.respondToNextSend(with: [.rejected(.syncFinal), .interrupted(.syncTransient)])
        try await fails(.syncTransient) { try await replica.sync() }
        #expect(await replica.transport.operations() == [.fetch(inventory: true), .send(2)])
        #expect(try await replica.store.sync.diagnostics().pending == 2)
        try await replica.sync()
        #expect(try await replica.store.sync.diagnostics().pending == 0)
    }

    @Test func stoppedRunDropsAnAcknowledgementEvenAfterRestart() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        _ = try await a.capture("Pending across off and on")
        await a.transport.afterNextSend { () throws(KnotError) in
            await a.core.stop()
            await a.core.start()
        }
        try await a.sync()
        #expect(try await a.store.sync.diagnostics().pending == 2)
        try await a.sync()
        #expect(try await a.store.sync.diagnostics().pending == 0)
    }

    @Test func aSendAcknowledgesOnlyTheVersionItCarried() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let receipt = try await a.capture("Initial synthetic version")
        let segment = try #require(receipt.segmentIDs.first)
        await a.transport.afterNextSend { () throws(KnotError) in
            _ = try await a.notes.replaceText(
                TextReplacement(segment: segment, text: "Edited in flight", origin: .edited, writer: .app))
        }
        try await a.sync()
        #expect(try await a.store.sync.diagnostics().pending == 1)
        try await a.sync()
        let server = await sim.cloud.records(in: ReplicaSimulation.development)
        #expect(
            server[WireAddress(.segment, segment.description)]?.record.fields["text"]
                == .encryptedString("Edited in flight"))
        #expect(try await a.store.sync.diagnostics().pending == 0)
    }

    @Test func batchesRespectTheRecordCapAndFieldBudget() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        for index in 0..<130 {
            _ = try await a.capture("Synthetic capture \(index)")
        }
        try await a.sync()
        #expect(await a.transport.operations() == [.fetch(inventory: true), .send(250), .send(10)])

        let b = try sim.replica(1)
        let text = String(repeating: "x", count: Limits.segmentTextBytes)
        for _ in 0..<6 { _ = try await b.capture(text) }
        try await b.sync()
        // Six text fields exceed 1.5 MB, even though each record is legal alone.
        let batches = await b.transport.operations().filter {
            if case .send = $0 { return true }
            return false
        }
        #expect(batches.count == 2)
        #expect(try await b.store.sync.diagnostics().pending == 0)
    }

    @Test func consentForAnEarlierSwitchCannotAuthorizeTheNextAccount() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        _ = try await replica.capture("Keep this local until the new prompt is answered")
        let second = SyncDestination(account: "synthetic-B", environment: .development)
        let third = SyncDestination(account: "synthetic-C", environment: .development)
        await replica.transport.changeDestination(second)
        try await replica.sync()
        #expect(await replica.status() == .paused(.accountChanged))
        let secondFence = try await replica.fence()
        var prompts = replica.core.statusUpdates().makeAsyncIterator()
        #expect(await prompts.next() == .paused(.accountChanged))
        await replica.transport.changeDestination(third)
        await replica.core.answer(.accountChanged, .upload)
        #expect(try await replica.fence() != secondFence)
        try await replica.sync()
        #expect(await replica.status() == .paused(.accountChanged))
        #expect(await sim.cloud.records(in: third).isEmpty)
        #expect(try await replica.store.sync.diagnostics().pending == 2)
        await replica.core.answer(.accountChanged, .upload)
        try await replica.sync()
        #expect(try await replica.store.sync.diagnostics().pending == 0)
        #expect(await prompts.next() == .paused(.accountChanged))
    }

    @Test func accountEventFencesTheAcknowledgementOfAnActiveSend() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        _ = try await replica.capture("Queued on the earlier account")
        await replica.transport.afterNextSend { () throws(KnotError) in
            guard let before = await replica.core.generation else { throw .unexpected }
            await replica.transport.changeDestination(
                SyncDestination(account: "synthetic-new", environment: .development))
            try await replica.core.pause(.accountChanged, generation: before)
            #expect(await replica.core.generation != before)
        }
        try await replica.sync()
        #expect(await replica.status() == .paused(.accountChanged))
        #expect(try await replica.store.sync.diagnostics().pending == 2)
    }

    @Test func failedAccountLookupLeavesThePausePersisted() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        let receipt = try await replica.capture("Keep this local while account lookup fails")
        let before = await replica.transport.operations()
        await replica.transport.failNextDestination(.syncTransient)
        try await fails(.syncTransient) {
            try await replica.core.pause(.accountChanged, generation: replica.fence())
        }
        #expect(try await replica.store.sync.question() == .accountChanged)
        await replica.core.stop()
        try await replica.sync()
        #expect(await replica.status() == .paused(.accountChanged))
        #expect(await replica.transport.operations() == before)
        let remote = await sim.cloud.records(in: ReplicaSimulation.development)
        #expect(remote[WireAddress(.note, receipt.noteID.description)] == nil)
        #expect(try await replica.store.sync.diagnostics().pending == 2)
    }

    @Test(arguments: [SyncQuestion.accountChanged, .environmentChanged], [false, true])
    func accountEventBindsBeforeFirstConsent(question: SyncQuestion, legacyPause: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        let receipt = try await replica.capture("Pending before a destination change")
        if legacyPause {
            try await replica.store.sync.setQuestion(.largeDelete(notes: 2, ofTotal: 2), generation: replica.fence())
            await replica.core.stop()
            await replica.core.start()
            guard case .idle = await replica.status() else {
                Issue.record("Expected an idle startup before recovery")
                return
            }
        }
        let next =
            question == .environmentChanged
            ? ReplicaSimulation.production : SyncDestination(account: "synthetic-new", environment: .development)
        await replica.transport.changeDestination(next)
        try await replica.core.pause(question, generation: replica.fence())
        #expect(await replica.status() == .paused(question))
        await replica.core.answer(question, .upload)
        try await replica.sync()
        let remote = await sim.cloud.records(in: next)
        #expect(remote[WireAddress(.note, receipt.noteID.description)] != nil)
        #expect(try await replica.store.sync.diagnostics().pending == 0)
    }

    @Test func signingBackIntoTheSameAccountAcceptsFirstConsent() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        let receipt = try await replica.capture("Pending before sign-out")
        await replica.transport.changeDestination(nil)
        try await replica.core.pause(.signedOut, generation: replica.fence())
        #expect(await replica.status() == .paused(.signedOut))
        await replica.transport.changeDestination(ReplicaSimulation.development)
        await replica.core.answer(.signedOut, .upload)
        try await replica.sync()
        let remote = await sim.cloud.records(in: ReplicaSimulation.development)
        #expect(remote[WireAddress(.note, receipt.noteID.description)] != nil)
        #expect(try await replica.store.sync.diagnostics().pending == 0)
    }

    @Test func rebuildingADeletedZoneRecreatesKnownFieldsOfOpaqueCloudRecords() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let destination = ReplicaSimulation.development
        let address = WireAddress(zone: .stream, kind: "Future", name: "opaque-with-file")
        let staged = sim.root.appending(path: "opaque-staging")
        try Data([1, 2, 3]).write(to: staged)
        let cloud = CKRecord(recordType: address.kind, recordID: address.cloudID)
        cloud["futureAsset"] = CKAsset(fileURL: staged)
        cloud["futureEmptyList"] = NSArray()
        cloud["futureData"] = Data([7])
        await sim.cloud.insert(try WireRecord(cloud: cloud), in: destination)
        try await replica.sync()
        await sim.cloud.removeStream(destination, reason: .deleted)
        _ = await sim.cloud.create(destination)
        try await replica.sync()
        #expect(await replica.status() == .paused(.zoneRemoved(.deleted)))
        await replica.core.answer(.zoneRemoved(.deleted), .upload)
        try await replica.sync()
        let sent = try #require(await sim.cloud.records(in: destination)[address]?.record)
        #expect(sent.fields["futureData"] == .data(Data([7])))
        #expect(sent.fields["futureEmptyList"] != nil)
        // Archive values are rebuilt without portable handles to unknown file fields.
        #expect(sent.fields["futureAsset"] == nil)
    }

    @Test func oversizedOpaqueRecordDoesNotBlockItsSibling() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let install = FakeInstallIdentity()
        let replica = try sim.replica(0, install: install)
        let destination = ReplicaSimulation.development
        let large = WireRecord(
            address: WireAddress(zone: .stream, kind: "Future", name: "a"), fields: ["value": .data(Data([1]))])
        let legal = WireRecord(
            address: WireAddress(zone: .stream, kind: "Future", name: "b"), fields: ["value": .data(Data([2]))])
        await sim.cloud.insert(large, in: destination)
        await sim.cloud.insert(legal, in: destination)
        try await replica.sync()
        await sim.cloud.removeStream(destination, reason: .deleted)
        _ = await sim.cloud.create(destination)
        try await replica.sync()
        await replica.core.answer(.zoneRemoved(.deleted), .upload)
        await replica.transport.rejectOversized(large.address)
        let before = await replica.transport.operations().count
        try await replica.sync()
        #expect(
            Array(await replica.transport.operations().dropFirst(before)) == [
                .fetch(inventory: true), .send(2), .send(1), .send(1),
            ])
        let records = await sim.cloud.records(in: destination)
        #expect(records[large.address] == nil)
        #expect(records[legal.address]?.record.fields == legal.fields)
        #expect(await replica.status() == .paused(.recordTooLarge(count: 1)))
        #expect(try await replica.store.sync.diagnostics().pending == 1)
        #expect(try await replica.store.sync.sendableWorkCount() == 0)
        let after = await replica.transport.operations().count
        try await replica.sync()
        #expect(Array(await replica.transport.operations().dropFirst(after)) == [.fetch(inventory: false)])
        await replica.core.stop()
        try replica.store.database.close()
        let reopened = try sim.replica(0, install: install)
        try await reopened.sync()
        // This transport would accept the oversized record if it were accidentally offered again.
        #expect(await reopened.transport.operations() == [.fetch(inventory: false)])
        #expect(await reopened.status() == .paused(.recordTooLarge(count: 1)))
    }

    @Test func aPartialLimitRetriesTheRejectedRecordBeforeIsolation() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        _ = try await replica.capture("Two legal records")
        await replica.transport.partiallyLimitNextBatch()
        try await replica.sync()
        #expect(await replica.transport.operations() == [.fetch(inventory: true), .send(2), .send(1)])
        #expect(try await replica.store.sync.diagnostics().pending == 0)
        #expect(try await replica.store.sync.diagnostics().recordTooLarge == 0)
    }

    private func fails(_ expected: KnotError, _ action: () async throws -> Void) async throws {
        do {
            try await action()
            Issue.record("Expected \(expected.code)")
        } catch let error as KnotError {
            #expect(error.code == expected.code)
        }
    }
}
