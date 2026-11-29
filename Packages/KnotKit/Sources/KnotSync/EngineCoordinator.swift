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
        var failure: KnotError?
    }

    private struct Send {
        var changes: [WireChange]
        let addresses: [WireAddress]
        var results: [WireAddress: WireSendResult] = [:]
        var failure: KnotError?
        var finished = false
    }

    let epoch: UUID
    private let expectedAccount: String
    private let pendingCount: @Sendable () async throws(KnotError) -> Int
    private let wake: @Sendable () -> Void
    private let accountChanged: @Sendable (UUID, SyncQuestion) -> Void
    private var valid = true
    private var fetch: Fetch?
    private var send: Send?
    private var zoneLoss: ZoneLoss?
    private var manualFetch = false
    private var manualSend = false

    init(
        epoch: UUID, expectedAccount: String, pendingCount: @escaping @Sendable () async throws(KnotError) -> Int,
        wake: @escaping @Sendable () -> Void, accountChanged: @escaping @Sendable (UUID, SyncQuestion) -> Void
    ) {
        self.epoch = epoch
        self.expectedAccount = expectedAccount
        self.pendingCount = pendingCount
        self.wake = wake
        self.accountChanged = accountChanged
    }

    func invalidate() {
        valid = false
        fetch = nil
        send = nil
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
    }

    func reportedLoss() -> ZoneLoss? { zoneLoss }

    func clearReportedLoss() { zoneLoss = nil }

    func startFetch(inventory: Bool, receive: @escaping Receiver) throws(KnotError) {
        try ensureValid()
        fetch = Fetch(receive: receive, inventory: inventory)
    }

    func fetchOptions(_ proposed: CKSyncEngine.FetchChangesOptions, scheduled: Bool)
        -> CKSyncEngine.FetchChangesOptions
    {
        var options = proposed
        let stream = WireZone.stream.cloudID
        options.scope = .zoneIDs(valid && !scheduled && fetch != nil && proposed.scope.contains(stream) ? [stream] : [])
        options.prioritizedZoneIDs = options.prioritizedZoneIDs.filter { options.scope.contains($0) }
        return options
    }

    func beganFetch(scheduled: Bool) { manualFetch = !scheduled }

    func receivedRecords(_ records: [(record: CKRecord, serverDate: Date?)], deleted: [WireAddress]) async {
        guard valid, manualFetch, let fetch, !fetch.finished, fetch.failure == nil else { return }
        do throws(KnotError) {
            // CloudKit provides no server date for a hard deletion. Reconcile
            // absence against a fresh inventory instead of fabricating a date.
            if !fetch.inventory && !deleted.isEmpty { throw .syncUnknownItem }
            var mapped: [WireSave] = []
            for (record, date) in records where record.recordID.zoneID == WireZone.stream.cloudID {
                guard let date else { throw .syncFinal }
                mapped.append(WireSave(record: try WireRecord(cloud: record), serverDate: date))
            }
            try await fetch.receive(.batch(records: mapped, deletions: []))
        } catch {
            if valid { self.fetch?.failure = error }
        }
    }

    func receivedState(_ state: Data) async {
        guard valid, manualFetch, let fetch, fetch.failure == nil else { return }
        do throws(KnotError) {
            try await fetch.receive(.state(state))
        } catch {
            if valid { self.fetch?.failure = error }
        }
    }

    func finishedZone(_ zone: CKRecordZone.ID, failure: KnotError?) {
        guard valid, manualFetch, zone == WireZone.stream.cloudID, fetch != nil else { return }
        if let failure {
            if fetch?.failure == nil { fetch?.failure = failure }
        } else {
            fetch?.streamFinished = true
        }
    }

    func finishedFetch(scheduled: Bool, streamHasChanges: Bool) {
        guard valid else { return }
        if scheduled {
            if streamHasChanges { wake() }
        } else {
            fetch?.finished = true
        }
    }

    func endFetch(operationError: KnotError?) throws(KnotError) {
        defer {
            fetch = nil
            manualFetch = false
        }
        try ensureValid()
        if let operationError, operationError.code == KnotError.syncUnknownItem.code { throw operationError }
        if let failure = fetch?.failure ?? operationError { throw failure }
        guard fetch?.finished == true, fetch?.streamFinished == true else { throw .syncFinal }
    }

    func startSend(_ changes: [WireChange]) throws(KnotError) {
        try ensureValid()
        send = Send(changes: changes, addresses: changes.map(\.address))
    }

    func nextBatch(scope: CKSyncEngine.SendChangesOptions.Scope, scheduled: Bool)
        -> CKSyncEngine.RecordZoneChangeBatch?
    {
        guard valid, !scheduled, let changes = send?.changes, !changes.isEmpty else { return nil }
        do throws(KnotError) {
            var saves: [CKRecord] = []
            var deletes: [CKRecord.ID] = []
            // SyncCore's builder has already applied the byte and count budgets.
            for change in changes where change.address.zone == .stream && scope.contains(change.address.cloudID) {
                switch change {
                case .save(let record): saves.append(try record.cloudRecord())
                case .delete(let address, _): deletes.append(address.cloudID)
                }
            }
            send?.changes = []
            guard !saves.isEmpty || !deletes.isEmpty else { return nil }
            return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: saves, recordIDsToDelete: deletes)
        } catch {
            send?.failure = error
            return nil
        }
    }

    func beganSend(scheduled: Bool) { manualSend = !scheduled }

    func receivedSendResults(_ results: [CKRecord.ID: WireSendResult]) {
        guard valid, manualSend, let addresses = send?.addresses else { return }
        for address in addresses where address.zone == .stream {
            if let result = results[address.cloudID] { send?.results[address] = result }
        }
    }

    func finishedSend(scheduled: Bool) {
        guard valid, !scheduled else { return }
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
        for address in send.addresses where results[address] == nil {
            results[address] = .rejected(operationError ?? .syncFinal)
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
