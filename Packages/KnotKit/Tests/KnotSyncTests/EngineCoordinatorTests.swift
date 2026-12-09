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
            #expect(manual.scope.contains(stream))
            let scheduled = await coordinator.fetchOptions(options, scheduled: true)
            #expect(!scheduled.scope.contains(attachments))
            #expect(scheduled.scope.contains(stream))
        }
        await coordinator.invalidate()
        let stopped = await coordinator.fetchOptions(.init(), scheduled: false)
        #expect(!stopped.scope.contains(attachments))
    }

    @Test(arguments: [false, true])
    func scheduledFetchCoalescesWithPreparedReceiverAndWakesOnZoneLoss(inventory: Bool) async throws {
        let wakes = Mutex<[SyncWakeCause]>([])
        let states = Mutex<[Data]>([])
        let received = Mutex<[WireAddress]>([])
        let coordinator = makeCoordinator { cause in wakes.withLock { $0.append(cause) } }
        let wire = WireRecord.identity(UUID())
        try await coordinator.startFetch(
            inventory: inventory, checkpoint: { value in states.withLock { $0.append(value) } },
            receive: { event in
                if case .batch(let records, _) = event { received.withLock { $0 += records.map(\.record.address) } }
            })
        await coordinator.beganFetch(scheduled: true)
        await coordinator.receivedRecords([(try wire.cloudRecord(), .distantPast)], deleted: [])
        await coordinator.finishedZone(WireZone.stream.cloudID, failure: nil)
        await coordinator.reportedZoneLoss(.purged, zone: WireZone.stream.cloudID)
        await coordinator.finishedFetch(scheduled: true, streamHasChanges: false)
        try await coordinator.endFetch(operationError: nil)
        #expect(received.withLock { $0 } == [wire.address])
        await coordinator.receivedState(Data([1]))
        #expect(states.withLock { $0 } == [Data([1])])
        #expect(wakes.withLock { $0 } == [.scheduledZoneLoss])
        await coordinator.invalidate()
        await coordinator.receivedState(Data([2]))
        #expect(states.withLock { $0 } == [Data([1])])
    }

    @Test(arguments: [false, true])
    func scheduledFetchCompletionDoesNotFinishAManualFetch(scheduledFinishesBeforeManualBegins: Bool) async throws {
        let wakes = Mutex<[SyncWakeCause]>([])
        let received = Mutex<[WireAddress]>([])
        let coordinator = makeCoordinator { cause in wakes.withLock { $0.append(cause) } }
        let wires = try (0..<2).map { _ in
            try WireRecord(.note(Note(id: NoteID(uuid: UUID()), createdAt: .distantPast)))
        }
        await coordinator.beganFetch(scheduled: true)
        try await coordinator.startFetch(inventory: false) { event in
            if case .batch(let records, _) = event { received.withLock { $0 += records.map(\.record.address) } }
        }
        if !scheduledFinishesBeforeManualBegins { await coordinator.beganFetch(scheduled: false) }
        await coordinator.finishedFetch(scheduled: true, streamHasChanges: false)
        if scheduledFinishesBeforeManualBegins { await coordinator.beganFetch(scheduled: false) }
        let records = try wires.map { (try $0.cloudRecord(), Date.distantPast) }
        await coordinator.receivedRecords(records, deleted: [])
        await coordinator.finishedZone(WireZone.stream.cloudID, failure: nil)
        #expect(received.withLock { $0 } == wires.map(\.address))
        #expect(wakes.withLock { $0 }.isEmpty)
        #expect(!(await coordinator.needsReplay()))

        if scheduledFinishesBeforeManualBegins {
            // A scheduled completion recorded before the manual start cannot satisfy this fetch.
            await expectSyncError(.syncFinal) { try await coordinator.endFetch(operationError: nil) }
        } else {
            await coordinator.finishedFetch(scheduled: false, streamHasChanges: false)
            try await coordinator.endFetch(operationError: nil)
            #expect(!(await coordinator.needsReplay()))
        }
    }

    @Test func coalescedInventoryRequiresStreamCompletion() async throws {
        let coordinator = makeCoordinator()
        try await coordinator.startFetch(inventory: true) { _ in }
        await coordinator.beganFetch(scheduled: true)
        await coordinator.finishedFetch(scheduled: true, streamHasChanges: false)
        await expectSyncError(.syncFinal) { try await coordinator.endFetch(operationError: nil) }
    }

    @Test func zoneLossWakesWhileAnyScheduledFetchIsActive() async throws {
        let wakes = Mutex<[SyncWakeCause]>([])
        let coordinator = makeCoordinator { cause in wakes.withLock { $0.append(cause) } }
        let stream = WireZone.stream.cloudID
        await coordinator.beganFetch(scheduled: true)
        await coordinator.beganFetch(scheduled: true)
        try await coordinator.startFetch(inventory: false) { _ in }
        await coordinator.beganFetch(scheduled: false)
        await coordinator.finishedFetch(scheduled: false, streamHasChanges: false)
        await coordinator.finishedFetch(scheduled: true, streamHasChanges: false)
        await coordinator.reportedZoneLoss(.purged, zone: stream)
        await coordinator.finishedFetch(scheduled: true, streamHasChanges: false)
        await coordinator.reportedZoneLoss(.purged, zone: stream)
        // Manual finish while scheduled fetches remain active latches replay, so each subsequent
        // scheduled finish wakes replay, while zone loss wakes only while a scheduled fetch is active.
        #expect(wakes.withLock { $0 } == [.scheduledFetchReplay, .scheduledZoneLoss, .scheduledFetchReplay])
    }

    @Test func recordsAfterManualFetchCompletionRequireReplay() async throws {
        let wakes = Mutex<[SyncWakeCause]>([])
        let coordinator = makeCoordinator { cause in wakes.withLock { $0.append(cause) } }
        try await coordinator.startFetch(inventory: false) { _ in Issue.record("Received records after completion") }
        await coordinator.beganFetch(scheduled: false)
        await coordinator.finishedFetch(scheduled: false, streamHasChanges: false)
        let record = try WireRecord.identity(UUID()).cloudRecord()
        await coordinator.receivedRecords([(record, .distantPast)], deleted: [])
        #expect(await coordinator.needsReplay())
        #expect(wakes.withLock { $0 } == [.recordsWithoutReceiver])
        await expectSyncError(.syncTransient) { try await coordinator.endFetch(operationError: nil) }
    }

    @Test(arguments: [false, true])
    func aLaterScheduledFetchCannotLeakIntoACoalescedCompletion(inventory: Bool) async throws {
        let wakes = Mutex<[SyncWakeCause]>([])
        let receivedRecords = Mutex(0)
        let receivedStates = Mutex<[Data]>([])
        let coordinator = makeCoordinator { cause in wakes.withLock { $0.append(cause) } }
        let note = Note(id: NoteID(uuid: UUID()), createdAt: Date(timeIntervalSinceReferenceDate: 11))
        let record = try WireRecord(.note(note)).cloudRecord()

        // Case 1: scheduled fetch B starts after A completed and delivers records/state before endFetch.
        try await coordinator.startFetch(inventory: inventory) { event in
            switch event {
            case .batch(let batch, _): receivedRecords.withLock { $0 += batch.count }
            case .inventoryRemovals: break
            case .state(let state): receivedStates.withLock { $0.append(state) }
            }
        }
        await coordinator.beganFetch(scheduled: true)
        if inventory { await coordinator.finishedZone(WireZone.stream.cloudID, failure: nil) }
        await coordinator.finishedFetch(scheduled: true, streamHasChanges: false)

        await coordinator.beganFetch(scheduled: true)
        await coordinator.receivedRecords([(record, note.createdAt)], deleted: [])
        await coordinator.receivedState(Data([9]))
        await expectSyncError(.syncTransient) { try await coordinator.endFetch(operationError: nil) }
        #expect(receivedRecords.withLock { $0 } == 0)
        #expect(receivedStates.withLock { $0 }.isEmpty)
        #expect(wakes.withLock { $0 } == [.recordsWithoutReceiver])
        #expect(await coordinator.needsReplay())

        // Case 2: scheduled fetch B is still in flight with no batch yet when endFetch runs.
        let activeSecond = makeCoordinator()
        try await activeSecond.startFetch(inventory: inventory) { _ in }
        await activeSecond.beganFetch(scheduled: true)
        if inventory { await activeSecond.finishedZone(WireZone.stream.cloudID, failure: nil) }
        await activeSecond.finishedFetch(scheduled: true, streamHasChanges: false)
        await activeSecond.beganFetch(scheduled: true)
        await expectSyncError(.syncTransient) { try await activeSecond.endFetch(operationError: nil) }
        #expect(await activeSecond.needsReplay())

        // Case 3: for inventory, a later scheduled fetch cannot satisfy streamFinished for A.
        if inventory {
            let lateZone = makeCoordinator()
            try await lateZone.startFetch(inventory: true) { _ in }
            await lateZone.beganFetch(scheduled: true)
            await lateZone.finishedFetch(scheduled: true, streamHasChanges: false)
            await lateZone.beganFetch(scheduled: true)
            await lateZone.finishedZone(WireZone.stream.cloudID, failure: nil)
            await lateZone.finishedFetch(scheduled: true, streamHasChanges: false)
            await expectSyncError(.syncTransient) { try await lateZone.endFetch(operationError: nil) }
            #expect(await lateZone.needsReplay())
        }

        // Case 4: an explicit manual start after scheduled fetch B begins cannot bypass replay
        // or let endFetch settle while B is still active.
        let reopenedDuringB = makeCoordinator()
        let reopenedCount = Mutex(0)
        try await reopenedDuringB.startFetch(inventory: inventory) { event in
            if case .batch(let batch, _) = event { reopenedCount.withLock { $0 += batch.count } }
        }
        await reopenedDuringB.beganFetch(scheduled: true)
        if inventory { await reopenedDuringB.finishedZone(WireZone.stream.cloudID, failure: nil) }
        await reopenedDuringB.finishedFetch(scheduled: true, streamHasChanges: false)
        await reopenedDuringB.beganFetch(scheduled: true)
        await reopenedDuringB.beganFetch(scheduled: false)
        await reopenedDuringB.receivedRecords([(record, note.createdAt)], deleted: [])
        if inventory { await reopenedDuringB.finishedZone(WireZone.stream.cloudID, failure: nil) }
        await reopenedDuringB.finishedFetch(scheduled: false, streamHasChanges: false)
        await expectSyncError(.syncTransient) { try await reopenedDuringB.endFetch(operationError: nil) }
        #expect(reopenedCount.withLock { $0 } == 0)
        #expect(await reopenedDuringB.needsReplay())

        // Case 5: two overlapping scheduled fetches cannot hide B's zone failure behind A's completion.
        let overlappingZoneFailure = makeCoordinator()
        try await overlappingZoneFailure.startFetch(inventory: inventory) { _ in }
        await overlappingZoneFailure.beganFetch(scheduled: true)
        await overlappingZoneFailure.beganFetch(scheduled: true)
        if inventory { await overlappingZoneFailure.finishedZone(WireZone.stream.cloudID, failure: nil) }
        await overlappingZoneFailure.finishedFetch(scheduled: true, streamHasChanges: false)
        await overlappingZoneFailure.finishedZone(WireZone.stream.cloudID, failure: .syncTransient)
        await overlappingZoneFailure.finishedFetch(scheduled: true, streamHasChanges: false)
        await expectSyncError(.syncTransient) { try await overlappingZoneFailure.endFetch(operationError: nil) }
        #expect(await overlappingZoneFailure.needsReplay())

        // Case 6: a manual fetch finishing while an overlapping scheduled fetch is still active latches
        // replay immediately so B cannot advance state or settle even if B finishes before endFetch.
        let activeScheduledAtManualEnd = makeCoordinator()
        let lateStates = Mutex<[Data]>([])
        try await activeScheduledAtManualEnd.startFetch(inventory: inventory) { event in
            if case .state(let state) = event { lateStates.withLock { $0.append(state) } }
        }
        await activeScheduledAtManualEnd.beganFetch(scheduled: false)
        await activeScheduledAtManualEnd.beganFetch(scheduled: true)
        if inventory { await activeScheduledAtManualEnd.finishedZone(WireZone.stream.cloudID, failure: nil) }
        await activeScheduledAtManualEnd.finishedFetch(scheduled: false, streamHasChanges: false)
        await activeScheduledAtManualEnd.receivedState(Data([7]))
        await activeScheduledAtManualEnd.finishedFetch(scheduled: true, streamHasChanges: false)
        await expectSyncError(.syncTransient) { try await activeScheduledAtManualEnd.endFetch(operationError: nil) }
        #expect(lateStates.withLock { $0 }.isEmpty)
        #expect(await activeScheduledAtManualEnd.needsReplay())
    }

    @Test func unconsumedScheduledChangesRequireReplayBeforePersistingState() async throws {
        let coordinator = makeCoordinator()
        await coordinator.beganFetch(scheduled: true)
        let record = try WireRecord.identity(UUID()).cloudRecord()
        await coordinator.receivedRecords([(record, Date())], deleted: [])
        #expect(await coordinator.needsReplay())
    }

    @Test func laterInventoryDeletionRemovesAnEarlierSaveFromSeenSet() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        try await replica.sync()
        let generation = try await replica.fence()
        let repository = replica.store.sync
        let fetch = try await repository.beginFetch(fullInventory: true, generation: generation)
        let note = Note(id: replica.ids.make(), createdAt: replica.clock.now())
        let key = SyncRecordKey(.note, note.id.description)
        let wire = try WireRecord(.note(note))
        let coordinator = makeCoordinator()
        try await coordinator.startFetch(inventory: true) { (event) throws(KnotError) in
            switch event {
            case .batch(let records, _):
                for record in records {
                    if case .value(let value) = try record.record.decode(serverDate: record.serverDate) {
                        _ = try await repository.applyFetchedBatch([value], fetch: fetch, generation: generation)
                    }
                }
            case .inventoryRemovals(let keys):
                try await repository.removeFromInventory(
                    known: keys.compactMap(\.storeKey), opaque: [], fetch: fetch, generation: generation)
            case .state: break
            }
        }
        let date = replica.clock.now()
        await coordinator.receivedRecords([(try wire.cloudRecord(), date)], deleted: [])
        await coordinator.receivedRecords([], deleted: [wire.address, WireAddress(.asset, UUID().uuidString)])
        await coordinator.finishedZone(WireZone.stream.cloudID, failure: nil)
        await coordinator.finishedFetch(scheduled: false, streamHasChanges: false)
        try await coordinator.endFetch(operationError: nil)
        _ = try await repository.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        let send = try await repository.beginSend(generation: generation)
        let pending = try await repository.nextPendingRecords(send: send, generation: generation) { _ in
            .include(fieldBytes: 0)
        }
        #expect(pending.allSatisfy { $0.key != key || $0.value == nil })
        #expect(try await replica.notes.note(note.id)?.note.deletedAt != nil)
    }

    @Test(arguments: [
        CKError.Code.limitExceeded, .zoneNotFound, .quotaExceeded, .serverResponseLost, .assetNotAvailable,
    ])
    func partialFailurePreservesItsActionableCause(_ code: CKError.Code) {
        let error = CKError(code)
        let wrapped = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["synthetic": error]])
        #expect(CloudFailure.translate(wrapped).code == CloudFailure.translate(error).code)
        #expect(CloudFailure.translate(wrapped).code != KnotError.syncFinal.code)
    }

    @Test func aWholeFetchRequiresACompletedStreamAndTheLastEvent() async throws {
        let stream = WireZone.stream.cloudID
        for failure: KnotError? in [.syncTransient, nil] {
            let coordinator = makeCoordinator()
            try await coordinator.startFetch(inventory: true) { _ in }
            await coordinator.beganFetch(scheduled: false)
            await coordinator.finishedZone(stream, failure: failure)
            if failure != nil { await coordinator.finishedFetch(scheduled: false, streamHasChanges: false) }
            await expectSyncError(failure ?? .syncFinal) { try await coordinator.endFetch(operationError: nil) }
        }
        let coordinator = makeCoordinator()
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
            case .batch, .inventoryRemovals: throw .storeBusy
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
            epoch: UUID(), expectedAccount: "synthetic-account", pendingCount: { 0 }, wake: { _ in },
            accountChanged: { _, question in accounts.withLock { $0.append(question) } })
        let accepted = WireRecord.identity(UUID())
        let other = WireAddress(.note, UUID().uuidString)
        let attachment = WireAddress(.asset, UUID().uuidString)
        #expect(try await coordinator.pendingWork() == false)
        let mustSignal = try await coordinator.startSend([
            .save(accepted), .delete(other, systemFields: nil), .delete(attachment, systemFields: nil),
        ])
        #expect(mustSignal)
        await coordinator.beganSend(scheduled: false)
        let batch = try #require(
            await coordinator.nextBatch(
                scope: .recordIDs([accepted.address.cloudID, attachment.cloudID]), scheduled: false))
        #expect(batch.recordsToSave.map(\.recordID) == [accepted.address.cloudID])
        #expect(batch.recordIDsToDelete.isEmpty)
        let remaining = await coordinator.nextBatch(scope: .all, scheduled: false)
        #expect(remaining?.recordIDsToDelete == [other.cloudID])

        await coordinator.changedAccount("another-synthetic-account")
        await coordinator.receivedSendResults([
            accepted.address.cloudID: .saved(systemFields: Data([1]), serverDate: .distantPast)
        ])
        await coordinator.finishedSend(scheduled: false)
        await expectSyncError(.cancelled) { _ = try await coordinator.endSend(operationError: nil) }
        #expect(accounts.withLock { $0 } == [.accountChanged])
    }

    @Test(arguments: [false, true])
    func scheduledSendPreservesManualAcknowledgements(scheduledFinishesBeforeManualBegins: Bool) async throws {
        let coordinator = makeCoordinator()
        let wires = try (0..<2).map { _ in
            try WireRecord(.note(Note(id: NoteID(uuid: UUID()), createdAt: .distantPast)))
        }
        let first = wires[0].address
        let second = wires[1].address
        let serverDate = Date(timeIntervalSinceReferenceDate: 55)
        try await coordinator.startSend(wires.map(WireChange.save))
        if scheduledFinishesBeforeManualBegins {
            await coordinator.beganSend(scheduled: true)
            #expect(await coordinator.nextBatch(scope: .all, scheduled: true) == nil)
            await coordinator.finishedSend(scheduled: true)
        }
        await coordinator.beganSend(scheduled: false)
        let batch = try #require(await coordinator.nextBatch(scope: .all, scheduled: false))
        #expect(batch.recordsToSave.map(\.recordID) == wires.map(\.address.cloudID))
        if !scheduledFinishesBeforeManualBegins {
            await coordinator.beganSend(scheduled: true)
            #expect(await coordinator.nextBatch(scope: .all, scheduled: true) == nil)
        }
        await coordinator.receivedSendResults([first.cloudID: .saved(systemFields: Data([1]), serverDate: serverDate)])
        if !scheduledFinishesBeforeManualBegins { await coordinator.finishedSend(scheduled: true) }
        await coordinator.receivedSendResults([second.cloudID: .saved(systemFields: Data([2]), serverDate: serverDate)])
        await coordinator.finishedSend(scheduled: false)
        await coordinator.receivedSendResults([second.cloudID: .rejected(.syncFinal)])

        let results = try await coordinator.endSend(operationError: nil)
        #expect(Set(results.keys) == [first, second])
        for (address, fields) in [(first, Data([1])), (second, Data([2]))] {
            guard case .saved(let savedFields, let savedDate) = results[address] else {
                Issue.record("Missing saved result for an offered record")
                continue
            }
            #expect(savedFields == fields)
            #expect(savedDate == serverDate)
        }
    }

    @Test(arguments: [CKError.Code.limitExceeded, .zoneBusy])
    func partialFailurePreservesTheOperationCauseForCascadedAndUnrequestedChanges(_ cause: CKError.Code) async throws {
        let partial = CKError(
            .partialFailure,
            userInfo: [
                CKPartialErrorsByItemIDKey: ["cause": CKError(cause), "cascade": CKError(.batchRequestFailed)]
            ])
        let failure = CloudFailure.translate(partial)
        #expect(failure.code == CloudFailure.translate(CKError(cause)).code)
        let first = WireAddress(.note, UUID().uuidString)
        let second = WireAddress(.note, UUID().uuidString)
        let coordinator = makeCoordinator()
        try await coordinator.startSend([.delete(first, systemFields: nil), .delete(second, systemFields: nil)])
        await coordinator.beganSend(scheduled: false)
        _ = await coordinator.nextBatch(scope: .recordIDs([first.cloudID]), scheduled: false)
        await coordinator.receivedSendResults([
            first.cloudID: .rejected(CloudFailure.translate(CKError(.batchRequestFailed)))
        ])
        let results = try await coordinator.endSend(operationError: failure)
        guard case .interrupted(let reported) = results[second] else {
            Issue.record("Missing failure for the unrequested record")
            return
        }
        #expect(reported.code == failure.code)
        if case .interrupted(let cascade) = results[first] {
            #expect(cascade.code == failure.code)
        } else {
            Issue.record("Missing failure for the cascaded record")
        }
    }

    @Test func operationUnknownItemDoesNotAcknowledgeAnUnrequestedDelete() async throws {
        let offered = WireAddress(.note, UUID().uuidString)
        let unoffered = WireAddress(.note, UUID().uuidString)
        let coordinator = makeCoordinator()
        try await coordinator.startSend([.delete(offered, systemFields: nil), .delete(unoffered, systemFields: nil)])
        await coordinator.beganSend(scheduled: false)
        let batch = await coordinator.nextBatch(scope: .recordIDs([offered.cloudID]), scheduled: false)
        #expect(batch?.recordIDsToDelete == [offered.cloudID])
        await coordinator.receivedSendResults([offered.cloudID: .rejected(.syncUnknownItem)])
        let response = try await coordinator.endSend(operationError: .syncUnknownItem)
        guard case .rejected(let itemError) = response[offered],
            case .interrupted(let operationError) = response[unoffered]
        else {
            Issue.record("Only a record-specific rejection can acknowledge absence")
            return
        }
        #expect(itemError.code == KnotError.syncUnknownItem.code)
        #expect(operationError.code == KnotError.syncUnknownItem.code)
    }

    @Test func onlySyncedSettingEditsWakeAnAlreadyEnabledEngine() {
        var before = KnotCore.Settings.defaults
        before.syncEnabled = true
        var next = before
        next.cleanupEnabled.toggle()
        #expect(LiveSyncEngine.syncedSettingsChanged(before, next))
        next = before
        next.englishVariant = .locale("en_GB")
        if next.englishVariant == before.englishVariant { next.englishVariant = .followRegion }
        #expect(LiveSyncEngine.syncedSettingsChanged(before, next))
        #expect(!LiveSyncEngine.syncedSettingsChanged(before, before))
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
            pendingCount: { () throws(KnotError) in try await repository.diagnostics().pending }, wake: { _ in },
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

    @Test func transportCallbacksDropDelegateTaskLocalsBeforeRunningSyncWork() async throws {
        let (wakeEvents, wakeContinuation) = AsyncStream<Bool>.makeStream()
        let (accountEvents, accountContinuation) = AsyncStream<(UUID, SyncQuestion, Bool)>.makeStream()
        let expectedEpoch = UUID()
        let callbacks = LiveSyncEngine.DetachedCallbacks.make(
            wake: { _ in wakeContinuation.yield(DelegateCallbackContext.inCallback) },
            accountChanged: { epoch, question in
                accountContinuation.yield((epoch, question, DelegateCallbackContext.inCallback))
            })
        let coordinator = EngineCoordinator(
            epoch: expectedEpoch, expectedAccount: "synthetic-account", pendingCount: { 0 }, wake: callbacks.wake,
            accountChanged: callbacks.accountChanged)

        let record = try WireRecord.identity(UUID()).cloudRecord()
        let detachedFlag = await DelegateCallbackContext.$inCallback.withValue(true) {
            await coordinator.beganFetch(scheduled: true)
            await coordinator.receivedRecords([(record, Date())], deleted: [])
            await coordinator.changedAccount("another-synthetic-account")
            let flag = Mutex(true)
            await LiveSyncEngine.detach { flag.withLock { $0 = DelegateCallbackContext.inCallback } }.value
            return flag.withLock { $0 }
        }

        var wakes = wakeEvents.makeAsyncIterator()
        #expect(await wakes.next() == false)

        var accounts = accountEvents.makeAsyncIterator()
        let (epoch, question, accountSawCallbackContext) = try #require(await accounts.next())
        #expect(epoch == expectedEpoch)
        #expect(question == .accountChanged)
        #expect(!accountSawCallbackContext)
        #expect(!detachedFlag)
    }

    private func makeCoordinator(wake: @escaping @Sendable (SyncWakeCause) -> Void = { _ in }) -> EngineCoordinator {
        EngineCoordinator(
            epoch: UUID(), expectedAccount: "synthetic-account", pendingCount: { 0 }, wake: wake,
            accountChanged: { _, _ in })
    }
}

private enum DelegateCallbackContext {
    @TaskLocal static var inCallback = false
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
