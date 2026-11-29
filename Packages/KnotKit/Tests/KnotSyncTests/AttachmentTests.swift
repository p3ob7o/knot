import CloudKit
import CryptoKit
import Foundation
import KnotCore
import KnotFakes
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
        #expect(try await repository.pendingAttachmentRemovals(generation: generation).isEmpty)
        replica.clock.advance(by: 3601)
        #expect(try await repository.pendingAttachmentRemovals(generation: generation) == [assetID])
        #expect(try await repository.pendingAttachmentRemovals(generation: generation, after: assetID).isEmpty)
        #expect(try await repository.isCurrentAttachment(assetID, generation: generation) == false)
        #expect(try await repository.ownsAttachment(asset, generation: generation))
        var unrelated = asset
        unrelated.sha256 = String(repeating: "0", count: 64)
        #expect(try await repository.ownsAttachment(unrelated, generation: generation) == false)
        try await repository.finishAttachmentRemoval(assetID, cloudRecordMissing: true, generation: generation)
        #expect(try await repository.pendingAttachmentRemovals(generation: generation).isEmpty)
        #expect(try await repository.ownsAttachment(asset, generation: generation) == false)
    }

    @Test func revokedAuthorizationRefusesPlacementEvenAfterReceivingTheFile() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let staged = sim.root.appending(path: "revoked-asset")
        let bytes = Data([1, 9])
        try bytes.write(to: staged)
        let asset = makeAsset(bytes)
        let allowed = Mutex(true)
        let source = AttachmentRecords(
            read: { (_, keys) throws(KnotError) in
                let record = try WireRecord(.asset(asset)).cloudRecord()
                if keys.contains("file") {
                    record["file"] = CKAsset(fileURL: staged)
                    allowed.withLock { $0 = false }
                }
                return record
            },
            authorize: { () throws(KnotError) in
                guard allowed.withLock({ $0 }) else { throw .cancelled }
            })
        let fetcher = SyncingAssetFetcher(
            files: replica.store.assets, local: replica.store.fetcher, source: source, record: { $0 })
        await expectSyncError(.cancelled) { _ = try await fetcher.fetch(asset) { _ in } }
        #expect(try await replica.store.assets.find(asset.id, kind: asset.kind) == nil)
    }

    @Test(arguments: [false, true])
    func receiverRemovalClearsPeaksAndRetriesFailedUnlinksAfterReopen(unlinkFails: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let install = FakeInstallIdentity()
        let owner = try sim.replica(0, install: install)
        let receiver = try sim.replica(1)
        let capture: CaptureID = owner.ids.make()
        let id: AssetID = owner.ids.make()
        let file = try await owner.store.assets.place(Data([3]), as: id, kind: .audio)
        var asset = Asset(id: id, segmentID: SegmentID(capture), kind: .audio, byteCount: 1, sha256: file.sha256)
        _ = try await owner.notes.record(
            NewCapture(
                id: capture, kind: .voice, origin: .init(source: .device(owner.store.database.deviceID), surface: .app),
                launchID: owner.ids.make(), placement: .newNote, startedAt: owner.clock.now(),
                endedAt: owner.clock.now(), body: .file(asset, duration: .seconds(1)), revision: 1))
        try await owner.edit(asset.segmentID, "Keep the synthetic transcript")
        let peaks = RecordingPeaks(framesPerValue: 2_400, values: [1, 2, 3]).encoded()
        try await owner.notes.setPeaks(peaks, of: asset.segmentID)
        #expect(try await owner.notes.peaks(of: asset.segmentID) == peaks)
        try await owner.sync()
        let ownerGeneration = try await owner.fence()
        try await owner.store.sync.finishAttachmentUpload(
            asset, systemFields: Data([5]), serverDate: owner.clock.now(), generation: ownerGeneration)
        try await receiver.sync()
        let receiverGeneration = try await receiver.fence()
        #expect(try await receiver.notes.asset(id) == nil)
        asset.availability = .remote
        _ = try await receiver.store.sync.recordAttachment(asset, generation: receiverGeneration)
        var changes = receiver.notes.changeSignals().makeAsyncIterator()
        _ = try await receiver.notes.removeRecording(of: asset.segmentID)
        #expect(await changes.next() != nil)
        #expect(try await receiver.store.sync.pendingAttachmentRemovals(generation: receiverGeneration) == [id])
        #expect(try await receiver.store.sync.ownsAttachment(asset, generation: receiverGeneration))
        try await receiver.sync()
        let parkedFile = sim.root.appending(path: "parked-recording")
        if unlinkFails {
            // POSIX unlink refuses a directory. Restore the file after the first removal attempt.
            try FileManager.default.moveItem(at: file.url, to: parkedFile)
            try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: false)
        }
        try await owner.sync()
        #expect(try await owner.notes.segment(asset.segmentID)?.segment.assetID == nil)
        #expect(try await owner.notes.asset(id) == nil)
        #expect(try await owner.notes.peaks(of: asset.segmentID) == nil)
        #expect(try await owner.store.sync.pendingAttachmentRemovals(generation: ownerGeneration) == [id])
        if unlinkFails {
            try FileManager.default.removeItem(at: file.url)
            try FileManager.default.moveItem(at: parkedFile, to: file.url)
            await owner.core.stop()
            try owner.store.database.close()
            let reopened = try sim.replica(0, install: install)
            #expect(try await reopened.store.assets.find(id, kind: .audio) != nil)
            try await reopened.sync()
            #expect(try await reopened.store.assets.find(id, kind: .audio) == nil)
        } else {
            #expect(try await owner.store.assets.find(id, kind: .audio) == nil)
        }
    }

    @Test func missingFilesAndUnpublishedTombstonesDoNotBlockStream() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let text = try await replica.capture("Independent synthetic note")
        var recordings: [Asset] = []
        for _ in 0..<2 {
            let capture: CaptureID = replica.ids.make()
            let id: AssetID = replica.ids.make()
            let file = try await replica.store.assets.place(Data([3]), as: id, kind: .audio)
            let asset = Asset(id: id, segmentID: SegmentID(capture), kind: .audio, byteCount: 1, sha256: file.sha256)
            _ = try await replica.notes.record(
                NewCapture(
                    id: capture, kind: .voice,
                    origin: .init(source: .device(replica.store.database.deviceID), surface: .app),
                    launchID: replica.ids.make(), placement: .newNote, startedAt: replica.clock.now(),
                    endedAt: replica.clock.now(), body: .file(asset, duration: .seconds(1)), revision: 1))
            recordings.append(asset)
        }
        try await replica.sync()
        let missing = recordings[0]
        let file = try #require(try await replica.store.assets.find(missing.id, kind: missing.kind))
        try FileManager.default.removeItem(at: file.url)
        try await replica.edit(missing.segmentID, "Still sync this text")
        let tombstone = recordings[1]
        _ = try await replica.notes.delete(.segment(tombstone.segmentID))
        _ = try await replica.notes.setTitle("Independent edit", of: text.noteID, ifRevision: nil)
        let repository = replica.store.sync
        let generation = try await replica.fence()
        let uploader = AttachmentUploader(
            store: repository, files: replica.store.assets,
            source: AttachmentUploadStub(notes: replica.notes, failure: .syncFinal))
        try await uploader.send(generation: generation)
        #expect(try await replica.notes.asset(missing.id)?.availability == .remote)
        let send = try await repository.beginSend(generation: generation)
        let pending = try await repository.nextPendingRecords(
            send: send, generation: generation, requirePublishedAttachment: true
        ) { _ in .include(fieldBytes: 0) }
        #expect(pending.contains { $0.key == SyncRecordKey(.note, text.noteID.description) })
        #expect(pending.contains { $0.key == SyncRecordKey(.segment, tombstone.segmentID.description) })
        #expect(pending.contains { $0.key == SyncRecordKey(.segment, missing.segmentID.description) })
    }

    @Test func transferTeardownJoinsTheCancelledWorker() async {
        let joined = Mutex(false)
        let cancelled = Mutex(false)
        let waiter = AsyncStream<Void>.makeStream()
        let progress = AsyncStream<Void>.makeStream()
        let transfer = LiveSyncEngine.Transfer(
            cancel: { cancelled.withLock { $0 = true } },
            join: {
                progress.continuation.yield(())
                for await _ in waiter.stream { break }
                joined.withLock { $0 = true }
            })
        let stop = Task {
            await LiveSyncEngine.Transfer.cancelAndJoin([transfer]) {
                #expect(cancelled.withLock { $0 })
            }
            #expect(joined.withLock { $0 })
        }
        var arrivals = progress.stream.makeAsyncIterator()
        _ = await arrivals.next()
        #expect(!joined.withLock { $0 })
        waiter.continuation.yield(())
        await stop.value
        waiter.continuation.finish()
        progress.continuation.finish()
    }

    @Test func cancelledReplacementDiscardsBytesEvenWhenTheOldRowSaidLocal() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let capture: CaptureID = replica.ids.make()
        let id: AssetID = replica.ids.make()
        let data = Data([8, 1])
        let file = try await replica.store.assets.place(data, as: id, kind: .audio)
        let asset = Asset(
            id: id, segmentID: SegmentID(capture), kind: .audio, byteCount: file.byteCount, sha256: file.sha256)
        _ = try await replica.notes.record(
            NewCapture(
                id: capture, kind: .voice,
                origin: .init(source: .device(replica.store.database.deviceID), surface: .app),
                launchID: replica.ids.make(), placement: .newNote, startedAt: replica.clock.now(),
                endedAt: replica.clock.now(), body: .file(asset, duration: .seconds(1)), revision: 1))
        try await replica.sync()
        try FileManager.default.removeItem(at: file.url)
        #expect(try await replica.notes.asset(id)?.availability == .local)
        let staged = sim.root.appending(path: "replacement")
        try data.write(to: staged)
        let source = AttachmentRecords(
            read: { (_, keys) throws(KnotError) in
                let record = try WireRecord(.asset(asset)).cloudRecord()
                if keys.contains("file") { record["file"] = CKAsset(fileURL: staged) }
                return record
            }, authorize: {})
        let repository = replica.store.sync
        let generation = try await replica.fence()
        let fetcher = SyncingAssetFetcher(
            files: replica.store.assets, local: replica.store.fetcher, source: source,
            prepareMissing: { (value) throws(KnotError) in
                try await repository.markAttachmentMissing(value, generation: generation)
            },
            discard: { value in try? await repository.discardUnpublishedAttachment(value) },
            record: { (value) throws(KnotError) in
                try await repository.recordAttachment(value, generation: generation)
            })
        let download = Task { () async throws -> Void in
            _ = try await fetcher.fetch(asset) { fraction in
                if fraction == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await expectSyncError(.cancelled) { try await download.value }
        #expect(try await replica.store.assets.find(id, kind: .audio) == nil)
        #expect(try await replica.notes.asset(id)?.availability == .remote)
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
