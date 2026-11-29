import CloudKit
import CryptoKit
import Foundation
import KnotCore
import KnotStore
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotSync

struct AttachmentTests {
    @Test func syncingFetcherRunsTheContractAndMovesStagingBeforeReturning() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let staged = sim.root.appending(path: "staged-asset")
        let bytes = Data("Synthetic drawing bytes".utf8)
        try bytes.write(to: staged)
        let remote = makeAsset(bytes)
        let gone = makeAsset(bytes)
        let requests = Mutex<[[String]]>([])
        let source = AttachmentRecords(
            read: { (id, keys) throws(KnotError) in
                requests.withLock { $0.append(keys) }
                guard id.recordName == remote.id.description else { throw .syncUnknownItem }
                let record = try WireRecord(.asset(remote)).cloudRecord()
                if keys.contains("file") { record["file"] = CKAsset(fileURL: staged) }
                return record
            }, authorize: {})
        let store = replica.store
        try await AssetFetcherContract.run(remote: remote, gone: gone) {
            SyncingAssetFetcher(files: store.assets, local: store.fetcher, source: source, record: { $0 })
        }
        let keys = requests.withLock { $0 }
        #expect(
            keys == [
                AttachmentRecords.metadataKeys, AttachmentRecords.metadataKeys + ["file"],
                AttachmentRecords.metadataKeys,
            ])
        #expect(!FileManager.default.fileExists(atPath: staged.path))
        #expect(try await store.assets.find(remote.id, kind: remote.kind)?.sha256 == remote.sha256)
    }

    @Test func downloadedBytesAreVerifiedBeforePlacement() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let store = try sim.replica(0).store
        let staged = sim.root.appending(path: "wrong-asset")
        try Data([0x12]).write(to: staged)
        let remote = makeAsset(Data([0x34]))
        let source = AttachmentRecords(
            read: { (_, keys) throws(KnotError) in
                let record = try WireRecord(.asset(remote)).cloudRecord()
                if keys.contains("file") { record["file"] = CKAsset(fileURL: staged) }
                return record
            }, authorize: {})
        let fetcher = SyncingAssetFetcher(files: store.assets, local: store.fetcher, source: source, record: { $0 })
        await expectSyncError(.checksumMismatch) { _ = try await fetcher.fetch(remote) { _ in } }
        #expect(try await store.assets.find(remote.id, kind: remote.kind) == nil)
    }

    @Test func cancellingFromLastProgressLeavesAvailabilityUncommitted() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let store = try sim.replica(0).store
        let staged = sim.root.appending(path: "staged-asset")
        let bytes = Data([0x34])
        try bytes.write(to: staged)
        let remote = makeAsset(bytes)
        let source = AttachmentRecords(
            read: { (_, keys) throws(KnotError) in
                let record = try WireRecord(.asset(remote)).cloudRecord()
                if keys.contains("file") { record["file"] = CKAsset(fileURL: staged) }
                return record
            }, authorize: {})
        let recorded = Mutex(false)
        let fetcher = SyncingAssetFetcher(
            files: store.assets, local: store.fetcher, source: source,
            record: { asset in
                recorded.withLock { $0 = true }
                return asset
            })
        let task = Task { () async throws -> Void in
            _ = try await fetcher.fetch(remote) { progress in
                if progress == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await expectSyncError(.cancelled) { try await task.value }
        #expect(!recorded.withLock { $0 })
    }

    @Test(arguments: [KnotError.syncTransient, .syncQuotaExceeded, .cancelled])
    func aFailedUploadKeepsTheAssetPendingAndAReplayPublishesIt(_ failure: KnotError) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let id: CaptureID = replica.ids.make()
        let assetID: AssetID = replica.ids.make()
        let file = try await replica.store.assets.place(Data("Synthetic audio".utf8), as: assetID, kind: .audio)
        let asset = Asset(
            id: assetID, segmentID: SegmentID(id), kind: .audio, byteCount: file.byteCount, sha256: file.sha256)
        _ = try await replica.notes.record(
            NewCapture(
                id: id, kind: .voice, origin: .init(source: .device(replica.store.database.deviceID), surface: .app),
                launchID: replica.ids.make(), placement: .newNote, startedAt: replica.clock.now(),
                endedAt: replica.clock.now(), body: .file(asset, duration: .seconds(1)), revision: 1))
        let repository = replica.store.sync
        var generation = try await repository.beginRun()
        generation = try await repository.transitionAccount(
            "synthetic-account", environment: .development, generation: generation)
        generation = try await repository.observeZone(UUID(), generation: generation)
        let fetch = try await repository.beginFetch(fullInventory: true, generation: generation)
        _ = try await repository.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        #expect(try await replica.notes.asset(assetID)?.upload == .localOnly)
        #expect(try await repository.pendingAttachments(generation: generation).map(\.id) == [assetID])

        let sources = AttachmentUploadStub(notes: replica.notes, failure: failure)
        let uploader = AttachmentUploader(store: repository, files: replica.store.assets, source: sources)
        await expectSyncError(failure) { try await uploader.send(generation: generation) }
        #expect(try await replica.notes.asset(assetID)?.upload == .uploading)
        #expect(try await repository.pendingAttachments(generation: generation).map(\.id) == [assetID])
        try await uploader.send(generation: generation)
        #expect(try await replica.notes.asset(assetID)?.upload == .published)
        #expect(try await repository.pendingAttachments(generation: generation).isEmpty)
        #expect(await sources.states == [.uploading, .uploading])
    }

    @Test func aRemovedUploadIntentOnlyOwnsMatchingCloudMetadata() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let id: CaptureID = replica.ids.make()
        let assetID: AssetID = replica.ids.make()
        let file = try await replica.store.assets.place(Data([0x22]), as: assetID, kind: .audio)
        let asset = Asset(
            id: assetID, segmentID: SegmentID(id), kind: .audio, byteCount: file.byteCount, sha256: file.sha256)
        _ = try await replica.notes.record(
            NewCapture(
                id: id, kind: .voice, origin: .init(source: .device(replica.store.database.deviceID), surface: .app),
                launchID: replica.ids.make(), placement: .newNote, startedAt: replica.clock.now(),
                endedAt: replica.clock.now(), body: .file(asset, duration: .seconds(1)), revision: 1))
        let repository = replica.store.sync
        var generation = try await repository.beginRun()
        generation = try await repository.transitionAccount(
            "synthetic-account", environment: .development, generation: generation)
        generation = try await repository.observeZone(UUID(), generation: generation)
        try await repository.beginAttachmentUpload(asset, generation: generation)
        try await replica.edit(asset.segmentID, "Retain the synthetic transcript")
        _ = try await replica.notes.removeRecording(of: asset.segmentID)
        #expect(try await repository.pendingAttachmentRemovals(generation: generation) == [assetID])
        try await repository.finishAttachmentRemoval(assetID, cloudRecordMissing: true, generation: generation)
        #expect(try await repository.pendingAttachmentRemovals(generation: generation) == [assetID])
        #expect(try await repository.pendingAttachmentRemovals(generation: generation, after: assetID).isEmpty)
        #expect(try await repository.isCurrentAttachment(assetID, generation: generation) == false)
        #expect(try await repository.ownsAttachment(asset, generation: generation))
        var unrelated = asset
        unrelated.sha256 = String(repeating: "0", count: 64)
        #expect(try await repository.ownsAttachment(unrelated, generation: generation) == false)
    }

    private func makeAsset(_ bytes: Data) -> Asset {
        Asset(
            id: .init(uuid: UUID()), segmentID: .init(uuid: UUID()), kind: .ink, byteCount: Int64(bytes.count),
            sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            availability: .remote, upload: .published)
    }
}

private actor AttachmentUploadStub: AttachmentUploadSource {
    let notes: any NoteStore
    var failure: KnotError?
    private(set) var states: [AssetUpload] = []

    init(notes: any NoteStore, failure: KnotError) {
        self.notes = notes
        self.failure = failure
    }

    func upload(_ asset: Asset, file: StoredFile) async throws(KnotError) -> WireSave {
        if let saved = try await notes.asset(asset.id) { states.append(saved.upload) }
        if let failure {
            self.failure = nil
            throw failure
        }
        var wire = try WireRecord(.asset(asset))
        wire.systemFields = Data([1])
        return WireSave(record: wire, serverDate: .distantPast)
    }

    func metadata(_ id: AssetID) async throws(KnotError) -> Asset { throw .syncUnknownItem }

    func remove(_ id: AssetID) async throws(KnotError) {}
}
