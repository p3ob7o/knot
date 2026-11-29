import CloudKit
import Foundation
import KnotCore
import KnotFakes
import KnotStore
import Synchronization
import Testing

@testable import KnotSync

struct EngineCoordinatorTests {
    @Test func scheduledAndManualScopesNeverIncludeAttachments() async throws {
        let coordinator = makeCoordinator()
        let stream = WireZone.stream.cloudID
        let attachments = WireZone.attachments.cloudID
        try await coordinator.startFetch(inventory: false) { _ in }
        for scope: CKSyncEngine.FetchChangesOptions.Scope in [
            .all, .allExcluding([attachments]), .zoneIDs([attachments, stream]), .zoneIDs([attachments]),
            .allExcluding([stream]),
        ] {
            var options = CKSyncEngine.FetchChangesOptions(scope: scope)
            options.prioritizedZoneIDs = [attachments, stream]
            let manual = await coordinator.fetchOptions(options, scheduled: false)
            #expect(!manual.scope.contains(attachments))
            #expect(!manual.prioritizedZoneIDs.contains(attachments))
            #expect(manual.scope.contains(stream) == scope.contains(stream))
            let scheduled = await coordinator.fetchOptions(options, scheduled: true)
            #expect(!scheduled.scope.contains(attachments))
            #expect(!scheduled.scope.contains(stream))
        }
        await coordinator.invalidate()
        let stopped = await coordinator.fetchOptions(.init(), scheduled: false)
        #expect(!stopped.scope.contains(stream))
    }

    @Test func aWholeFetchRequiresACompletedStreamAndTheLastEvent() async throws {
        let coordinator = makeCoordinator()
        let stream = WireZone.stream.cloudID
        for failure: KnotError? in [.syncTransient, nil] {
            try await coordinator.startFetch(inventory: true) { _ in }
            await coordinator.beganFetch(scheduled: false)
            await coordinator.finishedZone(stream, failure: failure)
            if failure != nil { await coordinator.finishedFetch(scheduled: false, streamHasChanges: false) }
            await expectSyncError(failure ?? .syncFinal) { try await coordinator.endFetch(operationError: nil) }
        }
        try await coordinator.startFetch(inventory: true) { _ in }
        await coordinator.beganFetch(scheduled: false)
        await coordinator.finishedZone(stream, failure: nil)
        await coordinator.finishedFetch(scheduled: false, streamHasChanges: false)
        try await coordinator.endFetch(operationError: nil)
    }

    @Test func failuresNeverAdvanceTheCheckpointPastAnUncommittedBatch() async throws {
        let coordinator = makeCoordinator()
        let states = Mutex<[Data]>([])
        try await coordinator.startFetch(inventory: true) { (event) throws(KnotError) in
            switch event {
            case .batch: throw .storeBusy
            case .state(let state): states.withLock { $0.append(state) }
            }
        }
        await coordinator.beganFetch(scheduled: false)
        await coordinator.receivedRecords([], deleted: [])
        await coordinator.receivedState(Data([1]))
        await coordinator.finishedZone(WireZone.stream.cloudID, failure: nil)
        await coordinator.finishedFetch(scheduled: false, streamHasChanges: false)
        await expectSyncError(.storeBusy) { try await coordinator.endFetch(operationError: nil) }
        #expect(states.withLock { $0 }.isEmpty)
    }

    @Test func datelessHardDeletionRequiresFreshInventory() async throws {
        let coordinator = makeCoordinator()
        let states = Mutex<[Data]>([])
        try await coordinator.startFetch(inventory: false) { event in
            if case .state(let state) = event { states.withLock { $0.append(state) } }
        }
        await coordinator.beganFetch(scheduled: false)
        await coordinator.receivedRecords([], deleted: [WireAddress(.note, UUID().uuidString)])
        await coordinator.receivedState(Data([1]))
        await expectSyncError(.syncUnknownItem) { try await coordinator.endFetch(operationError: nil) }
        #expect(states.withLock { $0 }.isEmpty)
    }

    @Test func offerRemovesOutOfScopeRecordsAndRejectsLateAcknowledgements() async throws {
        let accounts = Mutex<[SyncQuestion]>([])
        let coordinator = EngineCoordinator(
            epoch: UUID(), expectedAccount: "synthetic-account", pendingCount: { 0 }, wake: {},
            accountChanged: { _, question in accounts.withLock { $0.append(question) } })
        let accepted = WireRecord.identity(UUID())
        let other = WireAddress(.note, UUID().uuidString)
        let attachment = WireAddress(.asset, UUID().uuidString)
        try await coordinator.startSend([
            .save(accepted), .delete(other, systemFields: nil), .delete(attachment, systemFields: nil),
        ])
        await coordinator.beganSend(scheduled: false)
        let batch = try #require(
            await coordinator.nextBatch(
                scope: .recordIDs([accepted.address.cloudID, attachment.cloudID]), scheduled: false))
        #expect(batch.recordsToSave.map(\.recordID) == [accepted.address.cloudID])
        #expect(batch.recordIDsToDelete.isEmpty)
        #expect(await coordinator.nextBatch(scope: .all, scheduled: false) == nil)

        await coordinator.changedAccount("another-synthetic-account")
        await coordinator.receivedSendResults([
            accepted.address.cloudID: .saved(systemFields: Data([1]), serverDate: .distantPast)
        ])
        await coordinator.finishedSend(scheduled: false)
        await expectSyncError(.cancelled) { _ = try await coordinator.endSend(operationError: nil) }
        #expect(accounts.withLock { $0 } == [.accountChanged])
    }

    @Test func aSeparateSQLiteWriterReachesTheNextQueueReadAndClearsAfterAcknowledgement() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let install = FakeInstallIdentity()
        let location = sim.root.appending(path: "shared-replica")
        let reader = try sim.replica(0, install: install, in: location)
        let writer = try sim.replica(1, install: install, in: location)
        try #require(reader.store.database.locations.database == writer.store.database.locations.database)
        try #require(reader.store.database !== writer.store.database)
        try await reader.sync()
        let repository = reader.store.sync
        let coordinator = EngineCoordinator(
            epoch: UUID(), expectedAccount: "synthetic-account",
            pendingCount: { () throws(KnotError) in try await repository.diagnostics().pending }, wake: {},
            accountChanged: { _, _ in })
        #expect(try await coordinator.pendingWork() == false)
        let receipt = try await writer.capture("Synthetic capture written by a second SQLite writer")
        #expect(try await coordinator.pendingWork())
        try await reader.sync()
        #expect(try await coordinator.pendingWork() == false)
        let records = await sim.cloud.records(in: ReplicaSimulation.development)
        #expect(records[WireAddress(.note, receipt.noteID.description)] != nil)
    }

    @Test func aLegalRecordCanUseTheBatchOnItsOwn() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        _ = try await replica.capture("Two pending records")
        let repository = replica.store.sync
        var generation = try await repository.beginRun()
        generation = try await repository.transitionAccount(
            "synthetic-account", environment: .development, generation: generation)
        generation = try await repository.observeZone(UUID(), generation: generation)
        let fetch = try await repository.beginFetch(fullInventory: true, generation: generation)
        _ = try await repository.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        let send = try await repository.beginSend(generation: generation)

        let first = try await repository.nextPendingRecords(send: send, generation: generation, byteBudget: 1) { _ in
            .include(fieldBytes: 2)
        }
        let second = try await repository.nextPendingRecords(send: send, generation: generation, byteBudget: 1) { _ in
            .include(fieldBytes: 2)
        }
        #expect(first.count == 1 && second.count == 1)
        #expect(first.first?.key != second.first?.key)
    }

    @Test(arguments: [
        CKError.Code.limitExceeded, .quotaExceeded, .networkFailure, .notAuthenticated, .operationCancelled,
        .zoneNotFound,
    ])
    func cloudErrorsKeepTheirRecoveryMeaning(_ code: CKError.Code) {
        let time = Date(timeIntervalSinceReferenceDate: 55)
        let error = CKError(code, userInfo: [CKErrorRetryAfterKey: NSNumber(value: 12.0)])
        let reported = CloudFailure.translate(error, now: time)
        let expected: KnotError =
            switch code {
            case .limitExceeded: .syncLimitExceeded
            case .quotaExceeded: .syncQuotaExceeded
            case .networkFailure, .notAuthenticated: .syncTransient
            case .operationCancelled: .cancelled
            default: .syncZoneMissing
            }
        #expect(reported.code == expected.code)
        #expect(reported.context.retryAt == time.addingTimeInterval(12))
    }

    private func makeCoordinator() -> EngineCoordinator {
        EngineCoordinator(
            epoch: UUID(), expectedAccount: "synthetic-account", pendingCount: { 0 }, wake: {},
            accountChanged: { _, _ in })
    }
}

func expectSyncError(_ expected: KnotError, _ action: () async throws -> Void) async {
    do {
        try await action()
        Issue.record("Expected \(expected.code)")
    } catch let error as KnotError {
        #expect(error.code == expected.code)
    } catch {
        Issue.record("Expected a KnotError")
    }
}
