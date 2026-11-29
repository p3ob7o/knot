import CloudKit
import Foundation
import KnotCore

final class CloudEngineDelegate: CKSyncEngineDelegate {
    let coordinator: EngineCoordinator

    init(_ coordinator: EngineCoordinator) { self.coordinator = coordinator }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let state):
            if let data = try? JSONEncoder().encode(state.stateSerialization) {
                await coordinator.receivedState(data)
            }
        case .accountChange(let account):
            switch account.changeType {
            case .signIn(let user), .switchAccounts(_, let user):
                await coordinator.changedAccount(user.recordName)
            case .signOut:
                await coordinator.changedAccount(nil)
            @unknown default: break
            }
        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions {
                let loss: ZoneLoss
                switch deletion.reason {
                case .deleted: loss = .deleted
                case .purged: loss = .purged
                case .encryptedDataReset: loss = .encryptedDataReset
                @unknown default: continue
                }
                await coordinator.reportedZoneLoss(loss, zone: deletion.zoneID)
            }
        case .fetchedRecordZoneChanges(let changes):
            await coordinator.receivedRecords(
                changes.modifications.map { ($0.record, $0.record.modificationDate) },
                deleted: changes.deletions.compactMap { WireAddress(cloudID: $0.recordID, type: $0.recordType) })
        case .didFetchRecordZoneChanges(let zone):
            await coordinator.finishedZone(zone.zoneID, failure: zone.error.map { CloudFailure.translate($0) })
            if let error = zone.error, CloudFailure.translate(error).code == KnotError.syncZoneMissing.code {
                await coordinator.reportedZoneLoss(CloudFailure.zoneLoss(error), zone: zone.zoneID)
            }
        case .didFetchChanges(let completion):
            await coordinator.finishedFetch(
                scheduled: completion.context.reason == .scheduled,
                streamHasChanges: syncEngine.state.zoneIDsWithUnfetchedServerChanges.contains(WireZone.stream.cloudID))
        case .sentRecordZoneChanges(let changes):
            var results: [CKRecord.ID: WireSendResult] = [:]
            for record in changes.savedRecords {
                if let date = record.modificationDate {
                    results[record.recordID] = .saved(
                        systemFields: WireRecord.systemFields(of: record), serverDate: date)
                }
            }
            for id in changes.deletedRecordIDs {
                // The acknowledgement has no date and must not advance the server clock.
                results[id] = .deleted(serverDate: .distantPast)
            }
            for failure in changes.failedRecordSaves {
                results[failure.record.recordID] = .rejected(
                    await recordFailure(failure.error, failure.record.recordID))
            }
            for (id, error) in changes.failedRecordDeletes {
                results[id] = .rejected(await recordFailure(error, id))
            }
            await coordinator.receivedSendResults(results)
        case .didSendChanges(let completion):
            await coordinator.finishedSend(scheduled: completion.context.reason == .scheduled)
        case .willFetchChanges(let start):
            await coordinator.beganFetch(scheduled: start.context.reason == .scheduled)
        case .willSendChanges(let start):
            await coordinator.beganSend(scheduled: start.context.reason == .scheduled)
        case .sentDatabaseChanges, .willFetchRecordZoneChanges:
            break
        @unknown default:
            break
        }
    }

    private func recordFailure(_ error: CKError, _ id: CKRecord.ID) async -> KnotError {
        let failure = CloudFailure.translate(error)
        if failure.code == KnotError.syncZoneMissing.code {
            await coordinator.reportedZoneLoss(CloudFailure.zoneLoss(error), zone: id.zoneID)
        }
        return failure
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async
        -> CKSyncEngine.RecordZoneChangeBatch?
    {
        await coordinator.nextBatch(scope: context.options.scope, scheduled: context.reason == .scheduled)
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async
        -> CKSyncEngine.FetchChangesOptions
    {
        await coordinator.fetchOptions(context.options, scheduled: context.reason == .scheduled)
    }
}
