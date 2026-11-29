import Foundation
import KnotCore
import KnotStore

/// Requests stay bound to the destination that made them. A transport must reject a
/// request when its authenticated account or environment no longer matches.
struct SyncDestination: Hashable, Sendable {
    let account: String
    let environment: SyncEnvironment
}

enum StreamObservation: Equatable, Sendable {
    case present(UUID)
    case missing(ZoneLoss)
}

struct StreamScope: Sendable {
    let destination: SyncDestination
    let identity: UUID
}

struct WireFetch: Sendable {
    let scope: StreamScope
    /// Nil starts at fresh tokens. Stream is the only zone in the fetch scope.
    let state: Data?
    var checkpoint: (@Sendable (Data) async throws(KnotError) -> Void)? = nil
}

enum WireFetchEvent: Sendable {
    case batch(records: [WireSave], deletions: [WireDeletion])
    case inventoryRemovals([WireAddress])
    case state(Data)
}

struct WireSave: Equatable, Sendable {
    let record: WireRecord
    let serverDate: Date
}

struct WireDeletion: Sendable {
    let address: WireAddress
    let serverDate: Date
}

enum WireChange: Sendable {
    case save(WireRecord)
    case delete(WireAddress, systemFields: Data?)

    var address: WireAddress {
        switch self {
        case .save(let record): record.address
        case .delete(let address, _): address
        }
    }
}

enum WireSendResult: Sendable {
    case saved(systemFields: Data, serverDate: Date)
    case deleted(serverDate: Date)
    case rejected(KnotError)
    /// The operation failed before producing an authoritative result for this record.
    case interrupted(KnotError)
}

/// Separates the server protocol from the local merge. Fetch calls receive serially, awaits
/// each transaction, then returns only when the Stream fetch succeeds. The transport
/// supplies the actual server modification date for each record, including replays.
protocol SyncTransport: Sendable {
    func destination() async throws(KnotError) -> SyncDestination?
    func observeStream(in destination: SyncDestination) async throws(KnotError) -> StreamObservation
    /// Conditional creation. If another writer created Stream, return the winner's sentinel.
    func createStream(in destination: SyncDestination) async throws(KnotError) -> UUID
    func fetch(
        _ request: WireFetch, receive: @escaping @Sendable (WireFetchEvent) async throws(KnotError) -> Void
    ) async throws(KnotError)
    func send(_ changes: [WireChange], in scope: StreamScope) async throws(KnotError)
        -> [WireAddress: WireSendResult]
}
