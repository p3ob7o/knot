import CloudKit
import CryptoKit
import Foundation
import KnotCore
import KnotStore

protocol AttachmentSource: Sendable {
    func metadata(_ id: AssetID) async throws(KnotError) -> Asset
    func download(
        _ asset: Asset, place: @escaping @Sendable (URL) async throws(KnotError) -> StoredFile
    ) async throws(KnotError) -> StoredFile
}

struct SyncingAssetFetcher: AssetFetcher {
    let files: any AssetStore
    let local: any AssetFetcher
    let source: any AttachmentSource
    var authorize: @Sendable () async throws(KnotError) -> Void = {}
    var prepareMissing: @Sendable (Asset) async throws(KnotError) -> Void = { _ in }
    var discard: (@Sendable (Asset) async -> Void)? = nil
    let record: @Sendable (Asset) async throws(KnotError) -> Asset

    func fetch(_ asset: Asset, progress: @escaping @Sendable (Double) -> Void) async throws(KnotError) -> Asset {
        do throws(KnotError) {
            guard !Task.isCancelled else { throw .cancelled }
            if try await files.find(asset.id, kind: asset.kind) != nil {
                return try await local.fetch(asset, progress: progress)
            }
            let metadata = try await source.metadata(asset.id)
            guard metadata.id == asset.id, metadata.segmentID == asset.segmentID, metadata.kind == asset.kind,
                metadata.byteCount == asset.byteCount, metadata.sha256 == asset.sha256
            else { throw .checksumMismatch }
            progress(0)
            guard !Task.isCancelled else { throw .cancelled }
            try await prepareMissing(asset)
            let file = try await source.download(metadata) { url throws(KnotError) in
                // Check before moving an immutable file under its permanent ID.
                try Self.verifyStagedFile(url, against: metadata)
                try await authorize()
                guard !Task.isCancelled else { throw .cancelled }
                let file = try await files.move(url, as: asset.id, kind: asset.kind)
                do throws(KnotError) {
                    try await authorize()
                    guard !Task.isCancelled else { throw .cancelled }
                } catch {
                    if let discard {
                        await Task.detached { await discard(asset) }.value
                    } else {
                        await Task.detached { try? await files.remove(asset.id, kind: asset.kind) }.value
                    }
                    throw error
                }
                return file
            }
            guard file.sha256 == metadata.sha256, file.byteCount == metadata.byteCount else {
                throw .checksumMismatch
            }
            do throws(KnotError) {
                progress(1)
                try await authorize()
                guard !Task.isCancelled else { throw .cancelled }
                var downloaded = metadata
                downloaded.availability = .local
                return try await record(downloaded)
            } catch {
                if let discard { await Task.detached { await discard(asset) }.value }
                throw error
            }
        } catch {
            var context = error.context
            context.assetID = asset.id
            throw error.with(context)
        }
    }

    private static func verifyStagedFile(_ url: URL, against asset: Asset) throws(KnotError) {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            var count: Int64 = 0
            while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
                guard !Task.isCancelled else { throw KnotError.cancelled }
                count += Int64(data.count)
                guard count <= asset.byteCount else { throw KnotError.checksumMismatch }
                hash.update(data: data)
            }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard count == asset.byteCount, digest == asset.sha256 else { throw KnotError.checksumMismatch }
        } catch {
            throw error as? KnotError ?? .syncFinal
        }
    }
}

struct AttachmentRecords: AttachmentSource {
    static let metadataKeys = ["segmentID", "kind", "sha256", "byteCount"]
    let read: @Sendable (CKRecord.ID, [CKRecord.FieldKey]) async throws(KnotError) -> CKRecord
    let authorize: @Sendable () async throws(KnotError) -> Void

    func metadata(_ id: AssetID) async throws(KnotError) -> Asset {
        let record = try await fetch(id, keys: Self.metadataKeys)
        try await authorize()
        let metadata = try decode(record)
        guard metadata.id == id else { throw .syncFinal }
        return metadata
    }

    func download(
        _ asset: Asset, place: @escaping @Sendable (URL) async throws(KnotError) -> StoredFile
    ) async throws(KnotError) -> StoredFile {
        let record = try await fetch(asset.id, keys: Self.metadataKeys + ["file"])
        let metadata = try decode(record)
        guard metadata == asset else { throw .checksumMismatch }
        guard let staged = (record["file"] as? CKAsset)?.fileURL else { throw .syncUnknownItem }
        // Keep the record (and thus CKAsset) alive until AssetStore has moved the file.
        defer { withExtendedLifetime(record) {} }
        try await authorize()
        return try await place(staged)
    }

    func fetch(_ id: AssetID, keys: [CKRecord.FieldKey]) async throws(KnotError) -> CKRecord {
        try await authorize()
        let record = try await read(WireAddress(.asset, id.description).cloudID, keys)
        guard !Task.isCancelled else { throw .cancelled }
        return record
    }

    func decode(_ record: CKRecord) throws(KnotError) -> Asset {
        // This read carries no Stream timestamp or token.
        guard case .value(let mapped) = try WireRecord(cloud: record).decode(serverDate: .distantPast),
            case .asset(let asset) = mapped.value
        else { throw .syncFinal }
        return asset
    }
}

protocol AttachmentUploadSource: Sendable {
    func metadata(_ id: AssetID) async throws(KnotError) -> Asset
    func upload(_ asset: Asset, file: StoredFile) async throws(KnotError) -> WireSave
    func remove(_ id: AssetID) async throws(KnotError)
}

struct CloudAttachments: AttachmentUploadSource {
    let transport: CloudTransport
    let scope: StreamScope

    var records: AttachmentRecords {
        AttachmentRecords(
            read: { (id, keys) throws(KnotError) in
                do {
                    let results = try await transport.database.records(for: [id], desiredKeys: keys)
                    guard let result = results[id] else { throw KnotError.syncFinal }
                    return try result.get()
                } catch let error as CKError where error.code == .zoneNotFound {
                    throw .syncUnknownItem
                } catch {
                    throw CloudFailure.translate(error)
                }
            },
            authorize: { () throws(KnotError) in try await transport.requireDestination(scope.destination) })
    }

    func metadata(_ id: AssetID) async throws(KnotError) -> Asset { try await records.metadata(id) }

    func upload(_ asset: Asset, file: StoredFile) async throws(KnotError) -> WireSave {
        try await transport.requireDestination(scope.destination)
        do throws(KnotError) {
            return try await existing(asset)
        } catch  where error.code == KnotError.syncUnknownItem.code {
            // A cancelled save may have committed. Probe by record ID and create only
            // when absent, preserving a different record at that ID.
        }
        let wire = try WireRecord(.asset(asset))
        let record = try wire.cloudRecord()
        record["file"] = CKAsset(fileURL: file.url)
        var recreated = false
        while true {
            try await transport.requireDestination(scope.destination)
            do {
                let saved = try await transport.database.save(record)
                try await transport.requireDestination(scope.destination)
                guard let date = saved.modificationDate else { throw KnotError.syncFinal }
                return WireSave(record: try WireRecord(cloud: saved), serverDate: date)
            } catch let error as CKError
                where error.code == .zoneNotFound && CloudFailure.zoneLoss(error) == .deleted && !recreated
            {
                try await transport.requireDestination(scope.destination)
                do {
                    _ = try await transport.database.save(CKRecordZone(zoneID: WireZone.attachments.cloudID))
                } catch {
                    throw CloudFailure.translate(error)
                }
                recreated = true
            } catch let error as CKError where error.code == .serverRecordChanged {
                return try await existing(asset)
            } catch {
                throw CloudFailure.translate(error)
            }
        }
    }

    private func existing(_ asset: Asset) async throws(KnotError) -> WireSave {
        let record = try await records.fetch(asset.id, keys: AttachmentRecords.metadataKeys)
        try await transport.requireDestination(scope.destination)
        let metadata = try records.decode(record)
        guard metadata.sha256 == asset.sha256, metadata.byteCount == asset.byteCount,
            metadata.kind == asset.kind, metadata.segmentID == asset.segmentID
        else { throw .checksumMismatch }
        guard let date = record.modificationDate else { throw .syncFinal }
        return WireSave(record: try WireRecord(cloud: record), serverDate: date)
    }

    func remove(_ id: AssetID) async throws(KnotError) {
        try await transport.requireDestination(scope.destination)
        do {
            _ = try await transport.database.deleteRecord(withID: WireAddress(.asset, id.description).cloudID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            // A removal repeated after a kill is complete.
        } catch {
            throw CloudFailure.translate(error)
        }
        try await transport.requireDestination(scope.destination)
    }
}

struct AttachmentUploader: Sendable {
    let store: SyncRepository
    let files: any AssetStore
    let source: any AttachmentUploadSource
    var notes: (any NoteStore)? = nil

    func send(generation: SyncGeneration) async throws(KnotError) {
        while true {
            let pending = try await store.pendingAttachments(generation: generation)
            if pending.isEmpty { break }
            for asset in pending {
                guard let file = try await files.find(asset.id, kind: asset.kind) else {
                    try await store.markAttachmentMissing(asset, generation: generation)
                    continue
                }
                guard file.sha256 == asset.sha256, file.byteCount == asset.byteCount else {
                    throw .checksumMismatch.with(.init(assetID: asset.id))
                }
                try await store.beginAttachmentUpload(asset, generation: generation)
                let result = try await upload(asset, file: file, generation: generation)
                guard let fields = result.record.systemFields else { throw .syncFinal }
                try await store.finishAttachmentUpload(
                    asset, systemFields: fields, serverDate: result.serverDate, generation: generation)
            }
        }

        var cursor: AssetID?
        while true {
            let removals = try await store.pendingAttachmentRemovals(generation: generation, after: cursor)
            guard let last = removals.last else { return }
            for id in removals { try await remove(id, generation: generation) }
            cursor = last
        }
    }

    private func remove(_ id: AssetID, generation: SyncGeneration) async throws(KnotError) {
        do throws(KnotError) {
            let metadata = try await source.metadata(id)
            if try await store.ownsAttachment(metadata, generation: generation) {
                try await source.remove(id)
            }
        } catch  where error.code == KnotError.syncUnknownItem.code {
            try await store.finishAttachmentRemoval(id, cloudRecordMissing: true, generation: generation)
            return
        }
        try await store.finishAttachmentRemoval(id, generation: generation)
    }

    private func upload(_ asset: Asset, file: StoredFile, generation: SyncGeneration) async throws(KnotError)
        -> WireSave
    {
        let changes = notes?.changeSignals()
        let transfer = Task<Result<WireSave, KnotError>, Never> {
            do throws(KnotError) {
                guard try await store.isCurrentAttachment(asset.id, generation: generation) else {
                    throw .cancelled
                }
                return .success(try await source.upload(asset, file: file))
            } catch { return .failure(error) }
        }
        let watch = changes.map { changes in
            Task {
                for await _ in changes {
                    if (try? await store.isCurrentAttachment(asset.id, generation: generation)) == false {
                        transfer.cancel()
                        return
                    }
                }
            }
        }
        defer { watch?.cancel() }
        let result = await withTaskCancellationHandler {
            await transfer.value
        } onCancel: {
            transfer.cancel()
        }
        return try result.get()
    }
}
