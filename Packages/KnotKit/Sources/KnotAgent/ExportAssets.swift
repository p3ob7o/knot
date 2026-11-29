import Foundation
import KnotCore

/// Gives KnotExport the location of a file even when the store's digest read fails.
/// KnotExport can then distinguish a vanished file from one that is still there but unreadable.
public struct ExportAssets: AssetStore {
    private let store: any AssetStore
    private let notes: any NoteStore
    private let locations: StoreLocations

    public init(store: any AssetStore, notes: any NoteStore, locations: StoreLocations) {
        self.store = store
        self.notes = notes
        self.locations = locations
    }

    public func find(_ asset: AssetID, kind: AssetKind) async throws(KnotError) -> StoredFile? {
        do {
            if let found = try await store.find(asset, kind: kind) { return found }
        } catch  where error.code == KnotError.writeFailed.code {
            // A digest read is stronger than the lookup the exporter needs. Let it
            // report what the file does when opened and read.
        }
        let url = locations.asset(asset, kind: kind)
        switch PosixFileLayer().entryKind(url) {
        case .file?, .folder?:
            let row = try await notes.asset(asset)
            return StoredFile(
                asset: asset, kind: kind, url: url, byteCount: row?.byteCount ?? 0, sha256: row?.sha256 ?? "")
        case .symbolicLink?, .other?, nil:
            return nil
        }
    }

    public func place(_ data: Data, as asset: AssetID, kind: AssetKind) async throws(KnotError) -> StoredFile {
        try await store.place(data, as: asset, kind: kind)
    }

    public func move(_ source: URL, as asset: AssetID, kind: AssetKind) async throws(KnotError) -> StoredFile {
        try await store.move(source, as: asset, kind: kind)
    }

    public func verify(_ asset: AssetID, kind: AssetKind, sha256: String) async throws(KnotError) {
        try await store.verify(asset, kind: kind, sha256: sha256)
    }

    public func remove(_ asset: AssetID, kind: AssetKind) async throws(KnotError) {
        try await store.remove(asset, kind: kind)
    }
}
