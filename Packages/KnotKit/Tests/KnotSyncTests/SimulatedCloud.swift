import Foundation
import KnotCore
import KnotStore

@testable import KnotSync

/// Change tags and tokens are scoped to a destination and Stream's incarnation.
actor SimulatedCloud {
    private struct Zone {
        let identity: UUID
        var current: [WireAddress: WireSave] = [:]
        var latest: [WireAddress: Change] = [:]
    }

    private enum Change: Sendable {
        case save(WireSave, Int)
        case delete(WireDeletion, Int)

        var version: Int {
            switch self {
            case .save(_, let version), .delete(_, let version): version
            }
        }
    }

    static let epoch = Date(timeIntervalSince1970: 1_795_000_000)
    private var streams: [SyncDestination: Zone] = [:]
    private var attachments: [SyncDestination: [WireAddress: WireSave]] = [:]
    private var loss: [SyncDestination: ZoneLoss] = [:]
    private var sequence = 0
    private var clock = epoch
    private var seenSaves: Set<WireAddress> = []

    func observe(_ destination: SyncDestination) -> StreamObservation {
        if let zone = streams[destination] { return .present(zone.identity) }
        return .missing(loss[destination] ?? .deleted)
    }

    func create(_ destination: SyncDestination) -> UUID {
        if let zone = streams[destination] { return zone.identity }
        let identity = UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 0))
        let name = String(identity.uuidString.dropLast(8)) + String(format: "%08x", sequence + 1)
        let id = UUID(uuidString: name) ?? identity
        streams[destination] = Zone(identity: id)
        if attachments[destination] == nil { attachments[destination] = [:] }
        let sentinel = WireRecord.identity(id)
        commit(sentinel, in: destination)
        return id
    }

    func removeStream(_ destination: SyncDestination, reason: ZoneLoss) {
        streams.removeValue(forKey: destination)
        loss[destination] = reason
    }

    func advance(days: Int) { clock.addTimeInterval(Double(days) * 86_400) }

    func acknowledged() -> Set<WireAddress> { seenSaves }

    func hardDeletionCount(in destination: SyncDestination) -> Int {
        streams[destination]?.latest.values.count {
            if case .delete = $0 { return true }
            return false
        } ?? 0
    }

    func records(in destination: SyncDestination) -> [WireAddress: WireSave] {
        streams[destination]?.current ?? [:]
    }

    func insert(_ record: WireRecord, in destination: SyncDestination) {
        if record.address.zone == .stream {
            _ = create(destination)
            commit(record, in: destination)
        } else {
            let saved = WireSave(record: record, serverDate: clock)
            attachments[destination, default: [:]][record.address] = saved
        }
    }

    func purge(_ addresses: [WireAddress], in destination: SyncDestination, keepHistory: Bool) {
        for address in addresses {
            remove(address, in: destination)
            if !keepHistory { streams[destination]?.latest.removeValue(forKey: address) }
        }
    }

    func fetch(_ request: WireFetch, replayInventory: Bool) throws(KnotError)
        -> (records: [WireSave], deletions: [WireDeletion], state: Data)
    {
        let zone = try checked(request.scope)
        let prefix = zone.identity.uuidString + ":"
        let cursor: Int?
        if let token = request.state {
            let string = String(decoding: token, as: UTF8.self)
            guard string.hasPrefix(prefix), let parsed = Int(string.dropFirst(prefix.count)) else {
                throw .syncFinal
            }
            cursor = parsed
        } else {
            cursor = nil
        }
        var records: [WireSave] = []
        var deletions: [WireDeletion] = []
        if let cursor, !replayInventory {
            for change in zone.latest.values where change.version > cursor {
                switch change {
                case .save(let record, _): records.append(record)
                case .delete(let deletion, _): deletions.append(deletion)
                }
            }
        } else {
            records = Array(zone.current.values)
            if replayInventory {
                for change in zone.latest.values {
                    if case .delete(let deletion, _) = change { deletions.append(deletion) }
                }
            }
        }
        // Segment-first delivery exercises orphan staging both within and across batches.
        return (
            records.sorted {
                ($0.record.address.kind == "Segment" ? 0 : 1, $0.record.address.name) < (
                    $1.record.address.kind == "Segment" ? 0 : 1, $1.record.address.name
                )
            }, deletions.sorted { $0.address.name < $1.address.name },
            Data((prefix + String(sequence)).utf8)
        )
    }

    func send(_ changes: [WireChange], in scope: StreamScope) throws(KnotError) -> [WireAddress: WireSendResult] {
        _ = try checked(scope)
        var result: [WireAddress: WireSendResult] = [:]
        for change in changes {
            let address = change.address
            guard address.zone == .stream, address.kind != "ZoneIdentity" else { throw .syncFinal }
            let current = streams[scope.destination]?.current[address]
            switch change {
            case .save(let record):
                if current == nil, record.systemFields != nil {
                    result[address] = .rejected(.syncUnknownItem)
                    continue
                }
                guard record.systemFields == current?.record.systemFields else {
                    result[address] = .rejected(.syncServerRecordChanged)
                    continue
                }
                commit(record, in: scope.destination)
                guard let saved = streams[scope.destination]?.current[address], let tag = saved.record.systemFields
                else {
                    throw .syncFinal
                }
                seenSaves.insert(address)
                result[address] = .saved(systemFields: tag, serverDate: saved.serverDate)
            case .delete(_, let tag):
                if let current, tag != current.record.systemFields {
                    result[address] = .rejected(.syncServerRecordChanged)
                    continue
                }
                remove(address, in: scope.destination)
                result[address] = .deleted(serverDate: clock)
            }
        }
        return result
    }

    private func checked(_ scope: StreamScope) throws(KnotError) -> Zone {
        guard let zone = streams[scope.destination], zone.identity == scope.identity else { throw .syncZoneMissing }
        return zone
    }

    private func nextVersion() -> Int {
        sequence += 1
        clock.addTimeInterval(1)
        return sequence
    }

    private func commit(_ incoming: WireRecord, in destination: SyncDestination) {
        let version = nextVersion()
        var record = incoming
        record.systemFields = Data(String(version).utf8)
        let saved = WireSave(record: record, serverDate: clock)
        streams[destination]?.current[record.address] = saved
        streams[destination]?.latest[record.address] = .save(saved, version)
    }

    private func remove(_ address: WireAddress, in destination: SyncDestination) {
        let version = nextVersion()
        streams[destination]?.current.removeValue(forKey: address)
        streams[destination]?.latest[address] = .delete(WireDeletion(address: address, serverDate: clock), version)
    }
}

actor SimulatedTransport: SyncTransport {
    private let cloud: SimulatedCloud
    private var current: SyncDestination?
    private var failure: KnotError?
    private var sendFailure: KnotError?
    private var sendResults: [WireSendResult]?
    private var partialLimit = false
    private var tokens: [Data?] = []
    private(set) var deletionsDelivered = 0
    private var lossOnSend: ZoneLoss?
    private var fetchHook: (@Sendable () async throws(KnotError) -> Void)?
    private var sendHook: (@Sendable () async throws(KnotError) -> Void)?
    private var log: [Operation] = []
    private var maxBatch: Int?
    private var oversized: Set<WireAddress> = []
    private var destinationHook: (@Sendable () async -> Void)?
    private var observationHook: (@Sendable () async throws(KnotError) -> Void)?
    private(set) var scopeReads = 0
    private var destinationFailure: KnotError?
    private var interruptRecovery = false
    private var interruptInventory = false
    private var replay = false
    private var sendInventoryRemovals = false
    private var replayed: [WireSave] = []
    private var ordered: [WireSave] = []

    enum Operation: Equatable {
        case fetch(inventory: Bool)
        case send(Int)
    }

    init(_ cloud: SimulatedCloud, destination: SyncDestination) {
        self.cloud = cloud
        current = destination
    }

    func changeDestination(_ destination: SyncDestination?) { current = destination }
    func failNextSend(_ error: KnotError, interruptRecovery: Bool = false) {
        sendFailure = error
        self.interruptRecovery = interruptRecovery
    }
    func partiallyLimitNextBatch() { partialLimit = true }
    func respondToNextSend(with results: [WireSendResult]) { sendResults = results }
    func fetchTokens() -> [Data?] { tokens }
    func failNextFetch(_ error: KnotError) { failure = error }
    func loseOnNextSend(_ loss: ZoneLoss) { lossOnSend = loss }
    func afterNextFetchBatch(_ hook: @escaping @Sendable () async throws(KnotError) -> Void) { fetchHook = hook }
    func afterNextSend(_ hook: @escaping @Sendable () async throws(KnotError) -> Void) { sendHook = hook }
    func limitBatch(to max: Int?) { maxBatch = max }
    func rejectOversized(_ address: WireAddress) { oversized.insert(address) }
    func onNextDestination(_ hook: @escaping @Sendable () async -> Void) { destinationHook = hook }
    func onNextObservation(_ hook: @escaping @Sendable () async throws(KnotError) -> Void) {
        observationHook = hook
    }
    func failNextDestination(_ error: KnotError) { destinationFailure = error }
    func replayNextFetch() { replay = true }
    func deliverNextFetchDeletionsAsInventoryRemovals() {
        replay = true
        sendInventoryRemovals = true
    }
    func replay(_ record: WireSave) { replayed.append(record) }
    func deliverNextFetch(inOrder records: [WireSave]) { ordered = records }
    func operations() -> [Operation] { log }

    func destination() async throws(KnotError) -> SyncDestination? {
        scopeReads += 1
        if let failure = destinationFailure {
            destinationFailure = nil
            throw failure
        }
        let snapshot = current
        if let hook = destinationHook {
            destinationHook = nil
            await hook()
        }
        return snapshot
    }

    func observeStream(in destination: SyncDestination) async throws(KnotError) -> StreamObservation {
        scopeReads += 1
        if let hook = observationHook {
            observationHook = nil
            try await hook()
        }
        try check(destination)
        return await cloud.observe(destination)
    }

    func createStream(in destination: SyncDestination) async throws(KnotError) -> UUID {
        try check(destination)
        return await cloud.create(destination)
    }

    func fetch(
        _ request: WireFetch, receive: @escaping @Sendable (WireFetchEvent) async throws(KnotError) -> Void
    ) async throws(KnotError) {
        try check(request.scope.destination)
        log.append(.fetch(inventory: request.state == nil))
        tokens.append(request.state)
        if let failure {
            self.failure = nil
            throw failure
        }
        let delivery = try await cloud.fetch(request, replayInventory: replay)
        replay = false
        let orderedAddresses = Set(ordered.map(\.record.address))
        let batches = ordered + delivery.records.filter { !orderedAddresses.contains($0.record.address) } + replayed
        ordered.removeAll()
        replayed.removeAll()
        for record in batches {
            try check(request.scope.destination)
            try await receive(.batch(records: [record], deletions: []))
            if request.state == nil, interruptInventory {
                interruptInventory = false
                try await receive(.state(delivery.state))
                throw .syncTransient
            }
            if let hook = fetchHook {
                fetchHook = nil
                try await hook()
            }
        }
        if sendInventoryRemovals {
            sendInventoryRemovals = false
            try await receive(.inventoryRemovals(delivery.deletions.map(\.address)))
            deletionsDelivered += delivery.deletions.count
        } else {
            for deletion in delivery.deletions {
                try await receive(.batch(records: [], deletions: [deletion]))
                deletionsDelivered += 1
            }
        }
        try check(request.scope.destination)
        try await receive(.state(delivery.state))
    }

    func send(_ changes: [WireChange], in scope: StreamScope) async throws(KnotError)
        -> [WireAddress: WireSendResult]
    {
        try check(scope.destination)
        log.append(.send(changes.count))
        if let sendFailure {
            self.sendFailure = nil
            interruptInventory = interruptRecovery
            interruptRecovery = false
            throw sendFailure
        }
        if let sendResults {
            self.sendResults = nil
            return Dictionary(uniqueKeysWithValues: zip(changes.map(\.address), sendResults))
        }
        if let maxBatch, changes.count > maxBatch { throw .syncLimitExceeded }
        if changes.contains(where: { oversized.contains($0.address) }) { throw .syncLimitExceeded }
        if let lossOnSend {
            self.lossOnSend = nil
            await cloud.removeStream(scope.destination, reason: lossOnSend)
            throw .syncZoneMissing
        }
        var response: [WireAddress: WireSendResult]
        if partialLimit, changes.count > 1, let last = changes.last {
            partialLimit = false
            response = try await cloud.send(Array(changes.dropLast()), in: scope)
            response[last.address] = .rejected(.syncLimitExceeded)
        } else {
            response = try await cloud.send(changes, in: scope)
        }
        if let hook = sendHook {
            sendHook = nil
            try await hook()
        }
        return response
    }

    private func check(_ destination: SyncDestination) throws(KnotError) {
        guard current == destination, !Task.isCancelled else { throw .cancelled }
    }
}
