import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotUI

@Suite @MainActor struct NoteAttachmentTests {
    @Test func openingANoteRequestsItsRemoteAttachment() async throws {
        let rig = StoreRig()
        let receipt = try await rig.recording(at: rig.clock.now(), availability: .remote)
        let segment = try #require(try await rig.notes.segment(SegmentID(receipt.captureID)))
        let asset = try #require(segment.assetID)
        let fetcher = ScriptedAssetFetcher()
        fetcher.scriptRemote(asset)
        rig.environment.fetcher = fetcher
        let model = rig.open(receipt.noteID)
        await model.refresh()

        #expect(model.remoteAttachmentIDs == [asset])
        await model.fetchAttachments()
        #expect(fetcher.fetchCount == 1)
    }

    @Test(arguments: [false, true])
    func attachmentDownloadRefreshRespectsTheOutcomeOfANoteSwitch(typingStarts: Bool) async throws {
        let rig = StoreRig()
        let older = try await rig.recording(at: rig.clock.now(), availability: .remote)
        rig.clock.advance(by: 43)
        let fetcher = SuspendedAssetFetcher()
        rig.environment.fetcher = fetcher
        let model = rig.capture()
        await model.refresh()
        try #require(model.noteID == older.noteID)
        let attachment = try #require(model.remoteAttachmentIDs.first)

        defer { fetcher.release.continuation.finish() }
        let download = Task {
            defer { fetcher.started.continuation.finish() }
            await model.fetchAttachments()
        }
        var downloads = fetcher.started.stream.makeAsyncIterator()
        try #require(await downloads.next() == attachment)

        let newer = try await rig.recording(at: rig.clock.now(), placement: .newNote)
        rig.clock.advance(by: 43)
        let reading = AsyncStream<Void>.makeStream()
        let releaseRead = AsyncStream<Void>.makeStream()
        defer { releaseRead.continuation.finish() }
        await rig.notes.afterNextAssetRead {
            reading.continuation.yield(())
            for await _ in releaseRead.stream { break }
        }
        let refresh = Task {
            defer { reading.continuation.finish() }
            await model.refresh()
        }
        var reads = reading.stream.makeAsyncIterator()
        try #require(await reads.next() != nil)
        #expect(model.noteID == older.noteID)

        if typingStarts {
            model.fieldChanged("Draft typed during the note switch")
            await model.settle()
            releaseRead.continuation.finish()
            await refresh.value
            #expect(model.noteID == older.noteID)

            // The download's refresh is the only read that can show this edit.
            _ = try await rig.notes.setTitle("Edited while downloading", of: older.noteID, ifRevision: nil)
            fetcher.release.continuation.finish()
            await download.value
            #expect(model.noteID == older.noteID)
            #expect(model.record?.note.title == "Edited while downloading")
            return
        }

        fetcher.release.continuation.finish()
        await download.value
        releaseRead.continuation.finish()
        await refresh.value
        #expect(model.noteID == newer.noteID)
    }

    @Test func missingMetadataDoesNotBlockLocalRendering() async throws {
        let clock = FakeClock()
        let ids = SeededIDGenerator(seed: 8, clock: clock)
        let id: NoteID = ids.make()
        let attachment: AssetID = ids.make()
        let segment = try Segment(
            id: ids.make(), noteID: id, kind: .voice, origin: .cli, startedAt: clock.now(), endedAt: clock.now(),
            text: "Visible before CloudKit responds", textOrigin: .edited, state: .voice(.ready), assetID: attachment)
        let rig = StoreRig(seed: [
            NoteRecord(
                note: Note(id: id, createdAt: clock.now()), segments: [segment], storeID: ids.make(), generation: 0)
        ])
        let waiting = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        defer {
            release.continuation.finish()
            waiting.continuation.finish()
        }
        let model = NoteViewModel(
            environment: rig.environment, context: rig.context(), opening: id, announcer: rig.announcer,
            fetchAttachmentMetadata: { _ in
                waiting.continuation.yield(())
                for await _ in release.stream { break }
                return nil
            })
        let render = Task { await model.refresh() }
        var requests = waiting.stream.makeAsyncIterator()
        _ = await requests.next()
        #expect(!model.items.isEmpty)
        release.continuation.finish()
        await render.value
    }

    @Test func suspendedLocalReadCannotReplaceNewerTitle() async throws {
        let rig = StoreRig()
        let receipt = try await rig.recording(at: rig.clock.now())
        let model = rig.open(receipt.noteID)
        _ = try await rig.notes.setTitle("Earlier title", of: receipt.noteID, ifRevision: nil)
        await model.refresh()
        let waiting = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        await rig.notes.afterNextAssetRead {
            waiting.continuation.finish()
            for await _ in release.stream { break }
        }
        let older = Task { await model.refresh() }
        var read = waiting.stream.makeAsyncIterator()
        _ = await read.next()
        _ = try await rig.notes.setTitle("Newer title", of: receipt.noteID, ifRevision: nil)
        await model.refresh()
        #expect(model.record?.note.title == "Newer title")
        release.continuation.finish()
        await older.value
        #expect(model.record?.note.title == "Newer title")
    }

    @Test func failedMetadataRetriesAndAConcurrentLocalReadKeepsTheResult() async throws {
        let clock = FakeClock()
        let ids = SeededIDGenerator(seed: 9, clock: clock)
        let id: NoteID = ids.make()
        let attachment: AssetID = ids.make()
        let segment = try Segment(
            id: ids.make(), noteID: id, kind: .voice, origin: .cli, startedAt: clock.now(), endedAt: clock.now(),
            text: "Synthetic text with an attachment", textOrigin: .edited, state: .voice(.ready), assetID: attachment)
        let rig = StoreRig(seed: [
            NoteRecord(
                note: Note(id: id, createdAt: clock.now()), segments: [segment], storeID: ids.make(), generation: 0)
        ])
        let remote = Asset(
            id: attachment, segmentID: segment.id, kind: .audio, byteCount: 1,
            sha256: String(repeating: "a", count: 64), availability: .remote)
        let requests = Mutex(0)
        let lookup = AsyncStream<Void>.makeStream()
        let releaseLookup = AsyncStream<Void>.makeStream()
        defer { releaseLookup.continuation.finish() }
        let model = NoteViewModel(
            environment: rig.environment, context: rig.context(), opening: id, announcer: rig.announcer,
            fetchAttachmentMetadata: { _ throws(KnotError) in
                let attempt = requests.withLock { count in
                    count += 1
                    return count
                }
                lookup.continuation.yield(())
                for await _ in releaseLookup.stream { break }
                if attempt == 1 { throw .syncTransient }
                return remote
            })
        await model.refresh()
        var lookups = lookup.stream.makeAsyncIterator()
        _ = await lookups.next()
        releaseLookup.continuation.yield(())
        await model.metadataTask?.value
        #expect(model.remoteAttachmentIDs.isEmpty)
        #expect(requests.withLock { $0 } == 1)
        await model.refresh()
        guard let retry = model.metadataTask else {
            Issue.record("A local refresh should retry the failed lookup")
            return
        }
        _ = await lookups.next()

        let localRead = AsyncStream<Void>.makeStream()
        let releaseRead = AsyncStream<Void>.makeStream()
        await rig.notes.afterNextAssetRead {
            localRead.continuation.finish()
            for await _ in releaseRead.stream { break }
        }
        let refresh = Task { await model.refresh() }
        var reads = localRead.stream.makeAsyncIterator()
        _ = await reads.next()
        releaseLookup.continuation.yield(())
        await retry.value
        #expect(model.remoteAttachmentIDs == [attachment])
        releaseRead.continuation.finish()
        await refresh.value
        #expect(model.remoteAttachmentIDs == [attachment])
        #expect(requests.withLock { $0 } == 2)
    }

    @Test func sharingFindsTheFileOfTheSelectedSegment() async throws {
        let rig = StoreRig()
        let receipt = try await rig.recording(at: rig.clock.now())
        let segment = try #require(try await rig.notes.segment(SegmentID(receipt.captureID)))
        let asset = try #require(segment.assetID)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = FileAssetStore(locations: .testing(root: root), layer: PosixFileLayer())
        let file = try await assets.place(Data([1, 2, 3]), as: asset, kind: .audio)
        rig.environment.assets = assets
        let model = rig.open(receipt.noteID)
        await model.refresh()

        let share = try await model.shareFile(segment.id, timeZone: .gmt)
        #expect(share?.content == .file(file.url))
        #expect(share?.suggestedName?.hasSuffix(".m4a") == true)
    }
}

private struct SuspendedAssetFetcher: AssetFetcher {
    let started = AsyncStream<AssetID>.makeStream()
    let release = AsyncStream<Void>.makeStream()

    func fetch(_ asset: Asset, progress: @escaping @Sendable (Double) -> Void) async throws(KnotError) -> Asset {
        started.continuation.yield(asset.id)
        for await _ in release.stream { break }
        guard !Task.isCancelled else { throw .cancelled }
        var local = asset
        local.availability = .local
        progress(1)
        return local
    }
}
