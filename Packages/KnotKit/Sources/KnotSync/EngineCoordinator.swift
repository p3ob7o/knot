import CloudKit
import Foundation
import KnotCore
import KnotStore

/// One coordinator belongs to one engine instance. Invalidating it closes all callback
/// entry points before that engine is cancelled. SyncCore fences the store transactions
/// independently, including a transaction already awaiting the store when invalidated.
actor EngineCoordinator {
    typealias Receiver = @Sendable (WireFetchEvent) async throws(KnotError) -> Void

    private struct Fetch {
        let receive: Receiver
        let inventory: Bool
        var streamFinished = false
        var finished = false
        var coalescedScheduledFinished = false
        var failure: KnotError?
    }

    private struct Send {
        var changes: [WireChange]
        var offered: [WireAddress] = []
        var results: [WireAddress: WireSendResult] = [:]
        var failure: KnotError?
        var finished = false
    }

    let epoch: UUID
    private let expectedAccount: String
    private let pendingCount: @Sendable () async throws(KnotError) -> Int
    private let wake: @Sendable (SyncWakeCause) -> Void
    private let accountChanged: @Sendable (UUID, SyncQuestion) -> Void
    private var valid = true
    private var fetch: Fetch?
    private var send: Send?
    private var zoneLoss: ZoneLoss?
    private var scheduledFetchCount = 0
    private var manualFetchActive = false
    private var replayRequired = false
    private var checkpoint: (@Sendable (Data) async throws(KnotError) -> Void)?
    private var stateFailure: KnotError?
    private var manualSend = false

    init(
        epoch: UUID, expectedAccount: String, pendingCount: @escaping @Sendable () async throws(KnotError) -> Int,
        wake: @escaping @Sendable (SyncWakeCause) -> Void,
        accountChanged: @escaping @Sendable (UUID, SyncQuestion) -> Void
    ) {
        self.epoch = epoch
        self.expectedAccount = expectedAccount
        self.pendingCount = pendingCount
        self.wake = wake
        self.accountChanged = accountChanged
    }

    func invalidate() {
        valid = false
        checkpoint = nil
        fetch = nil
        send = nil
        manualFetchActive = false
        scheduledFetchCount = 0
        manualSend = false
    }

    func ensureValid() throws(KnotError) {
        guard valid, !Task.isCancelled else { throw .cancelled }
    }

    func changedAccount(_ account: String?) {
        guard valid, account != expectedAccount else { return }
        invalidate()
        accountChanged(epoch, account == nil ? .signedOut : .accountChanged)
    }

    func reportedZoneLoss(_ loss: ZoneLoss, zone: CKRecordZone.ID) {
        guard valid, zone == WireZone.stream.cloudID else { return }
        // A fresh engine may replay a historical loss. The next sentinel read
        // decides whether this applies to the current Stream.
        zoneLoss = loss
        if scheduledFetchCount > 0 { wake(.scheduledZoneLoss) }
    }

    func reportedLoss() -> ZoneLoss? { zoneLoss }

    func clearReportedLoss() { zoneLoss = nil }

    func needsReplay() -> Bool { replayRequired || stateFailure != nil }

    func startFetch(
        inventory: Bool, checkpoint: (@Sendable (Data) async throws(KnotError) -> Void)? = nil,
        receive: @escaping Receiver
    ) throws(KnotError) {
        try ensureValid()
        self.checkpoint = checkpoint
        manualFetchActive = false
        fetch = Fetch(receive: receive, inventory: inventory)
    }

    func fetchOptions(_ proposed: CKSyncEngine.FetchChangesOptions, scheduled: Bool)
        -> CKSyncEngine.FetchChangesOptions
    {
        var options = proposed
        options.scope = .allExcluding([WireZone.attachments.cloudID])
        options.prioritizedZoneIDs = options.prioritizedZoneIDs.filter { options.scope.contains($0) }
        return options
    }

    func beganFetch(scheduled: Bool) {
        guard valid else { return }
        if scheduled {
            scheduledFetchCount += 1
            // A scheduled fetch starting after a fetch has already completed makes subsequent
            // delegate callbacks ambiguous until the coordinator replays.
            if let fetch, fetch.finished || fetch.coalescedScheduledFinished {
                replayRequired = true
            }
        } else if fetch != nil {
            manualFetchActive = true
            fetch?.coalescedScheduledFinished = false
        }
    }

    func receivedRecords(_ records: [(record: CKRecord, serverDate: Date?)], deleted: [WireAddress]) async {
        guard valid else { return }
        let deletions = deleted.filter { $0.zone == .stream }
        guard let fetch, !fetch.finished, !fetch.coalescedScheduledFinished else {
            if !deletions.isEmpty || records.contains(where: { $0.record.recordID.zoneID == WireZone.stream.cloudID }) {
                replayRequired = true
                wake(.recordsWithoutReceiver)
            }
            return
        }
        guard fetch.failure == nil, !replayRequired else { return }
        do throws(KnotError) {
            // CloudKit provides no server date for a hard deletion. Reconcile
            // absence against a fresh inventory instead of fabricating a date.
            if !fetch.inventory && !deletions.isEmpty { throw .syncUnknownItem }
            var mapped: [WireSave] = []
            for (record, date) in records where record.recordID.zoneID == WireZone.stream.cloudID {
                guard let date else { throw .syncFinal }
                mapped.append(WireSave(record: try WireRecord(cloud: record), serverDate: date))
            }
            try await fetch.receive(.batch(records: mapped, deletions: []))
            if !deletions.isEmpty { try await fetch.receive(.inventoryRemovals(deletions)) }
        } catch {
            if valid { self.fetch?.failure = error }
        }
    }

    func receivedState(_ state: Data) async {
        guard valid, !replayRequired, stateFailure == nil, fetch?.failure == nil else { return }
        do throws(KnotError) {
            if let fetch {
                try await fetch.receive(.state(state))
            } else {
                try await checkpoint?(state)
            }
        } catch {
            if fetch != nil { fetch?.failure = error } else { stateFailure = error }
        }
    }

    func finishedZone(_ zone: CKRecordZone.ID, failure: KnotError?) {
        guard valid, zone == WireZone.stream.cloudID, let fetch else { return }
        if let failure {
            if fetch.finished || fetch.coalescedScheduledFinished {
                replayRequired = true
            } else if fetch.failure == nil {
                self.fetch?.failure = failure
            }
        } else if !fetch.finished, !fetch.coalescedScheduledFinished {
            self.fetch?.streamFinished = true
        }
    }

    func finishedFetch(scheduled: Bool, streamHasChanges: Bool) {
        guard valid else { return }
        if scheduled {
            if scheduledFetchCount > 0 { scheduledFetchCount -= 1 }
            // CloudKit may satisfy the manual request with a scheduled fetch only once
            // no other scheduled fetch remains in flight.
            if !manualFetchActive, scheduledFetchCount == 0 {
                fetch?.coalescedScheduledFinished = true
            }
            if replayRequired || streamHasChanges { wake(.scheduledFetchReplay) }
        } else {
            manualFetchActive = false
            if fetch != nil {
                fetch?.finished = true
                if scheduledFetchCount > 0 { replayRequired = true }
            }
        }
    }

    func endFetch(operationError: KnotError?) throws(KnotError) {
        var complete = false
        defer {
            fetch = nil
            manualFetchActive = false
            if !complete { replayRequired = true }
        }
        try ensureValid()
        if replayRequired { throw .syncTransient }
        if let operationError, operationError.code == KnotError.syncUnknownItem.code { throw operationError }
        if let failure = fetch?.failure ?? operationError { throw failure }
        if scheduledFetchCount > 0 { throw .syncTransient }
        guard let fetch, fetch.finished || fetch.coalescedScheduledFinished, !fetch.inventory || fetch.streamFinished
        else { throw .syncFinal }
        complete = true
    }

    @discardableResult
    func startSend(_ changes: [WireChange]) throws(KnotError) -> Bool {
        try ensureValid()
        send = Send(changes: changes)
        return !changes.isEmpty
    }

    func nextBatch(scope: CKSyncEngine.SendChangesOptions.Scope, scheduled: Bool)
        -> CKSyncEngine.RecordZoneChangeBatch?
    {
        guard valid, !scheduled, let changes = send?.changes, !changes.isEmpty else { return nil }
        do throws(KnotError) {
            var saves: [CKRecord] = []
            var deletes: [CKRecord.ID] = []
            // SyncCore's builder has already applied the byte and count budgets.
            let accepted = changes.filter { $0.address.zone == .stream && scope.contains($0.address.cloudID) }
            for change in accepted {
                switch change {
                case .save(let record): saves.append(try record.cloudRecord())
                case .delete(let address, _): deletes.append(address.cloudID)
                }
            }
            let keys = Set(accepted.map(\.address))
            send?.offered.append(contentsOf: accepted.map(\.address))
            send?.changes.removeAll { keys.contains($0.address) }
            guard !saves.isEmpty || !deletes.isEmpty else { return nil }
            return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: saves, recordIDsToDelete: deletes)
        } catch {
            send?.failure = error
            return nil
        }
    }

    func beganSend(scheduled: Bool) {
        guard valid else { return }
        if !scheduled { manualSend = true }
    }

    func receivedSendResults(_ results: [CKRecord.ID: WireSendResult]) {
        guard valid, manualSend, let addresses = send?.offered else { return }
        for address in addresses where address.zone == .stream {
            if let result = results[address.cloudID] { send?.results[address] = result }
        }
    }

    func finishedSend(scheduled: Bool) {
        guard valid, !scheduled else { return }
        manualSend = false
        send?.finished = true
    }

    func endSend(operationError: KnotError?) throws(KnotError) -> [WireAddress: WireSendResult] {
        defer {
            send = nil
            manualSend = false
        }
        try ensureValid()
        if let operationError, operationError.code == KnotError.cancelled.code { throw operationError }
        if let failure = send?.failure { throw failure }
        guard let send else { throw .cancelled }
        if let operationError, send.results.isEmpty { throw operationError }
        guard send.finished || operationError != nil else { throw .syncFinal }
        var results = send.results
        if let operationError, operationError.code != KnotError.syncFinal.code {
            for (address, result) in send.results {
                if case .rejected(let error) = result, error.context.engineCode == CKError.batchRequestFailed.rawValue {
                    results[address] = .interrupted(operationError)
                }
            }
        }
        let candidates = operationError == nil ? send.offered : send.offered + send.changes.map(\.address)
        for address in candidates where address.zone == .stream && results[address] == nil {
            results[address] = .interrupted(operationError ?? .syncFinal)
        }
        return results
    }

    /// Read from SQLite each time, including when the flag needs to be cleared.
    func pendingWork() async throws(KnotError) -> Bool {
        try ensureValid()
        let pending = try await pendingCount()
        try ensureValid()
        return pending > 0
    }
}
