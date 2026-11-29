import Foundation
import GRDB
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotStore

extension SyncStoreTests {
    @Test func rawAccountAndInstallIdentityNeverReachTheDatabaseOrExport() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let store = folders.make()
        let copy = folders.make().appending(path: "synthetic.sqlite")
        let install = UUID()
        let db = try StoreDatabase.open(
            locations: .testing(root: store), role: .app, installIdentity: StoreInstallIdentity(id: install))
        let sync = SyncRepository(notes: NoteRepository(database: db))
        let account = "synthetic-private-cloudkit-record-name-\(UUID().uuidString)"
        var generation = try await sync.transitionAccount(
            account, environment: .development, generation: sync.beginRun())
        generation = try await sync.observeZone(UUID(), generation: generation)
        let state = Data(account.utf8)
        try await sync.saveEngineState(state, generation: generation)
        #expect(try await sync.engineState(generation: generation) == state)
        let fetch = try await sync.beginFetch(fullInventory: false, generation: generation)
        _ = try await sync.applyFetchedBatch(
            [
                SyncFetchedRecord(
                    value: .setting(.appendWindow, value: "10"), systemFields: state, opaqueFields: state,
                    serverDate: Captures.base)
            ], fetch: fetch, generation: generation)
        try db.writeCopy(to: copy)
        try db.close()
        for url in [db.locations.database, copy] {
            let bytes = try Data(contentsOf: url)
            #expect(bytes.range(of: state) == nil)
            #expect(bytes.range(of: Data(install.uuidString.utf8)) == nil)
        }
    }

    @Test(arguments: [true, false])
    func acknowledgedLocalDeleteAgesOnServerTimeAndCleansUpItsClock(deleteNote: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        let segment = try #require(receipt.segmentIDs.first)
        _ = try await replica.notes.delete(deleteNote ? .note(receipt.noteID) : .segment(segment))
        try await replica.fetchReady()
        let sending = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(sending), send: sending)

        replica.captures.clock.advance(by: 40 * 86_400)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.note(receipt.noteID) != nil)
        #expect(try await replica.notes.segment(segment) != nil)

        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.setting(.appendWindow, value: "11"), minute: 31 * 24 * 60)],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        _ = try await replica.notes.purge(before: replica.captures.clock.now())
        #expect(try await replica.notes.note(receipt.noteID) == nil)
        #expect(try await replica.notes.segment(segment) == nil)
        let clocks = try await replica.db.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sync_delete_clock")
        }
        #expect(clocks == 0)
    }

    @Test func newerLiveSaveSupersedesAHeldDeleteAndSingleDeleteDoesNotPause() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let first = try await replica.record()
        let second = try await replica.record(10)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [],
            deletions: [first, second].map {
                SyncRemoteDeletion(
                    key: SyncRecordKey(.note, $0.noteID.description), serverDate: replica.captures.at(11))
            }, fetch: fetch, generation: replica.generation)
        let live = try #require(await replica.notes.note(first.noteID)?.note)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(live), minute: 12)], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.note(first.noteID)?.note.deletedAt == nil)
        #expect(try await replica.notes.note(second.noteID)?.note.deletedAt != nil)
        #expect(try await replica.sync.question() == nil)
    }

    @Test(arguments: [4.0, 5.0, 6.0])
    func softDeleteSettlesWithoutDiscardingTheOpenCapture(deletionMinute: Double) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let draft = replica.captures.draft("Synthetic open text", at: 5)
        let receipt = try await replica.notes.record(draft)
        var deleted = try #require(await replica.notes.note(receipt.noteID)?.note)
        deleted.deletedAt = replica.captures.at(deletionMinute)
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 6)], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
        #expect(try await replica.notes.note(receipt.noteID)?.note.deletedAt == deleted.deletedAt)
        let id = try #require(receipt.segmentIDs.first)
        #expect(try await replica.notes.capture(draft.id)?.outcome == .open)
        let successor = NoteID.successor(ofDeleted: receipt.noteID)
        #expect(try await replica.notes.segment(id)?.segment.noteID == successor)
        let ended = try await replica.notes.end(
            CaptureEnd(
                captureID: draft.id, endedAt: replica.captures.at(7),
                outcome: .stored(.text("Synthetic open text")), revision: 2))
        #expect(ended.noteID == successor)
        #expect(try await replica.notes.search("open", limit: 10) == [successor])
    }

    @Test func inventoryMovesAnUnsentChildOutOfAServerPurgedParent() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let synced = try await replica.record()
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(send), send: send)
        let unsent = try await replica.notes.record(replica.captures.typed("Synthetic unsent child", from: 2, to: 3))
        #expect(unsent.noteID == synced.noteID)
        let id = try #require(unsent.segmentIDs.first)
        let successor = NoteID.successor(ofDeleted: synced.noteID)
        for _ in 0..<2 {
            let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
            _ = try await replica.sync.settleFetch(fetch, everyZoneSucceeded: true, generation: replica.generation)
            #expect(try await replica.notes.note(synced.noteID)?.note.deletedAt != nil)
            let moved = try #require(await replica.notes.segment(id)?.segment)
            #expect(moved.noteID == successor)
            #expect(moved.deletedAt == nil)
        }
        let pendingSend = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(pendingSend)
        #expect(pending.contains { $0.key == SyncRecordKey(.note, successor.description) && $0.value != nil })
        #expect(pending.contains { $0.key == SyncRecordKey(.segment, id.description) && $0.value != nil })
    }

    @Test(arguments: [true, false])
    func remoteRestoreRevivesAnAcknowledgedLocalDeleteButKeepsAPendingDelete(acknowledged: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        let id = try #require(receipt.segmentIDs.first)
        let liveNote = try #require(await replica.notes.note(receipt.noteID)?.note)
        let liveSegment = try #require(await replica.notes.segment(id)?.segment)
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        try await replica.acknowledge(replica.pending(send), send: send)
        _ = try await replica.notes.delete(.segment(id))
        _ = try await replica.notes.delete(.note(receipt.noteID))
        if acknowledged {
            let another = try await replica.sync.beginSend(generation: replica.generation)
            try await replica.acknowledge(replica.pending(another), send: another)
        }
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [
                replica.incoming(.note(liveNote), minute: 2),
                replica.incoming(.segment(liveSegment, assetUpload: nil), minute: 2),
            ],
            fetch: fetch, generation: replica.generation)
        #expect((try await replica.notes.note(receipt.noteID)?.note.deletedAt == nil) == acknowledged)
        #expect((try await replica.notes.segment(id)?.segment.deletedAt == nil) == acknowledged)
    }

    @Test func delayedOlderSegmentCannotEraseAStagedMove() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let original: NoteID = replica.captures.ids.make()
        let target: NoteID = replica.captures.ids.make()
        let segment = try replica.segment(in: original)
        var moved = segment
        moved.noteID = target
        moved.noteGeneration = 1
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        for record in [
            replica.incoming(.note(Note(id: original, createdAt: Captures.base))),
            replica.incoming(.segment(moved, assetUpload: nil), minute: 1),
            replica.incoming(.segment(segment, assetUpload: nil), minute: 2),
            replica.incoming(.note(Note(id: target, createdAt: Captures.base))),
        ] {
            _ = try await replica.sync.applyFetchedBatch([record], fetch: fetch, generation: replica.generation)
        }
        #expect(try await replica.notes.segment(segment.id)?.segment.noteID == target)
        #expect(try await replica.notes.segment(segment.id)?.segment.noteGeneration == 1)
    }

    @Test func heldDeletionChainMovesCopiesOnceAndLateLeadMovesExistingCopies() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        // Pick a pair where the original note sorts first, so applying and relocating one
        // deletion at a time would leave the lead behind in that deleted successor.
        var original: NoteID = replica.captures.ids.make()
        while NoteID.successor(ofDeleted: original) < original { original = replica.captures.ids.make() }
        let middle = NoteID.successor(ofDeleted: original)
        let final = NoteID.successor(ofDeleted: middle)
        var lead = try replica.segment(in: original)
        lead.startedAt = replica.captures.at(3)
        var copy = try replica.segment(in: middle)
        copy.startedAt = lead.startedAt
        copy.conflictOf = lead.id
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        let note = Note(id: original, createdAt: Captures.base)
        let derived = Note(id: middle, createdAt: Captures.base)
        _ = try await replica.sync.applyFetchedBatch(
            [
                replica.incoming(.note(note)), replica.incoming(.note(derived)),
                replica.incoming(.segment(copy, assetUpload: nil)),
                replica.incoming(.segment(lead, assetUpload: nil)),
            ], fetch: fetch, generation: replica.generation)
        #expect(try await replica.notes.segment(copy.id)?.segment.noteID == original)
        var deleted = note
        var deletedDerived = derived
        deleted.deletedAt = replica.captures.at(1)
        deletedDerived.deletedAt = replica.captures.at(2)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(deleted), minute: 4), replica.incoming(.note(deletedDerived), minute: 4)],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(
            fetch, everyZoneSucceeded: true, largeDeleteShare: 1, generation: replica.generation)
        for segment in [lead, copy] {
            let stored = try #require(await replica.notes.segment(segment.id)?.segment)
            #expect(stored.noteID == final)
            #expect(stored.noteGeneration == 1)
        }
    }

    @Test func accountSwitchInvalidatesTokenAndReplaysAnUnsettledSoftDeletion() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let receipt = try await replica.record()
        var deleted = try #require(await replica.notes.note(receipt.noteID)?.note)
        deleted.deletedAt = replica.captures.at(2)
        let event = replica.incoming(.note(deleted), minute: 3)
        let first = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch([event], fetch: first, generation: replica.generation)
        try await replica.sync.saveEngineState(Data([19]), generation: replica.generation)
        let other = try await replica.sync.transitionAccount(
            "synthetic-second", environment: .development, generation: replica.generation)
        let returned = try await replica.sync.transitionAccount(
            "synthetic-first", environment: .development, generation: other)
        #expect(try await replica.sync.engineState(generation: returned) == nil)
        #expect(try await replica.sync.zoneIdentity(generation: returned) == replica.zone)
        try await replica.sync.answer(.accountChanged, .upload, generation: returned)
        let replay = try await replica.sync.beginFetch(fullInventory: false, generation: returned)
        _ = try await replica.sync.applyFetchedBatch([event], fetch: replay, generation: returned)
        _ = try await replica.sync.settleFetch(replay, everyZoneSucceeded: true, generation: returned)
        #expect(try await replica.notes.note(receipt.noteID)?.note.deletedAt == deleted.deletedAt)
    }

    @Test(arguments: [ZoneLoss.purged, .encryptedDataReset])
    func explicitZoneLossPausesEvenBeforeFirstAcknowledgement(loss: ZoneLoss) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        _ = try await replica.record()
        #expect(try await replica.sync.diagnostics().synced == 0)
        let lost = try await replica.sync.observeZone(nil, loss: loss, generation: replica.generation)
        let replacement = try await replica.sync.observeZone(UUID(), generation: lost)
        #expect(try await replica.sync.question() == .zoneRemoved(loss))
        let send = try await replica.sync.beginSend(generation: replacement)
        #expect(
            try await replica.sync.nextPendingRecords(send: send, generation: replacement) { _ in
                .include(fieldBytes: 0)
            }.isEmpty)
    }

    @Test func freshHistoricalZoneDeletionDoesNotPauseButPendingCapturesDo() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let db = try openStore(in: folders.make())
        let sync = SyncRepository(notes: NoteRepository(database: db))
        let generation = try await sync.transitionAccount(
            "synthetic", environment: .development, generation: sync.beginRun())
        let unused = try await sync.observeZone(nil, loss: .purged, generation: generation)
        #expect(unused == generation)
        #expect(try await sync.question() == nil)
        let clock = FakeClock(Captures.base)
        let captures = Captures(clock: clock, ids: SystemIDGenerator(), device: db.deviceID)
        _ = try await NoteRepository(database: db).record(captures.typed("Pending", from: 0, to: 1))
        _ = try await sync.observeZone(nil, loss: .purged, generation: generation)
        #expect(try await sync.question() == .zoneRemoved(.purged))
    }

    @Test func fetchedSettingsPublishAndEmptyNotesAreSendable() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let settings = try StoreSettings(database: replica.db, suiteName: folders.settingsSuite())
        let changes = settings.changes()
        var subscribed = changes.makeAsyncIterator()
        let initial = await subscribed.next()
        let note: NoteID = replica.captures.ids.make()
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [
                replica.incoming(.setting(.appendWindow, value: "11")),
                replica.incoming(.note(Note(id: note, createdAt: Captures.base))),
            ],
            fetch: fetch, generation: replica.generation)
        let changed = await SuiteWait.value("remote settings publication", limit: .seconds(5)) {
            var updates = changes.makeAsyncIterator()
            return await updates.next()
        }
        #expect(changed??.appendWindow.minutes == 11)
        #expect(initial?.appendWindow.minutes != 11)
        var attached = settings.changes().makeAsyncIterator()
        #expect(await attached.next()?.appendWindow.minutes == 11)
        #expect(try await replica.sync.diagnostics().pending == 0)
        _ = try await replica.notes.setTitle("Local title", of: note, ifRevision: nil)
        #expect(try await replica.sync.diagnostics().pending == 1)
    }

    @Test func emptyFetchSkipsVisibleNoteCountAndConsistencyReportsInvalidControl() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let statements = QueryPlanTests.Statements()
        let replica = try await Replica(
            in: folders.make(), hooks: StoreHooks(statements: { statements.add($0) }))
        _ = try await replica.record()
        statements.clear()
        try await replica.fetchReady()
        #expect(!statements.all.contains { $0.contains("COUNT(*) FROM note") })
        #expect(QueryPlanTests.isQuery("SELECT COUNT(*) FROM note"))
        try await replica.db.pool.write { db in
            try db.execute(
                sql: """
                    UPDATE sync_control SET account_digest = NULL, signed_in = 1, question = 'large_delete',
                        delete_count = NULL, delete_total = NULL WHERE singleton = 1
                    """)
        }
        #expect(try replica.db.consistencyProblems().map(\.code).contains("sync_control_invalid"))
    }
}

extension SyncStoreTests {
    @Test(arguments: [false, true])
    func workersFromBeforeAnOwnershipRoundTripCannotWriteResults(usePort: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let replica = try await Replica(in: folders.make())
        let port: any NoteStore = replica.notes
        let note: NoteID = replica.captures.ids.make()
        let voiceID: SegmentID = replica.captures.ids.make()
        let inkID: SegmentID = replica.captures.ids.make()
        let device = replica.db.deviceID
        var voice = try Segment(
            id: voiceID, noteID: note, kind: .voice, origin: .device(device), startedAt: Captures.base,
            endedAt: Captures.base, textOrigin: .rawTranscript, processingOwner: device, state: .voice(.transcribing))
        var ink = try Segment(
            id: inkID, noteID: note, kind: .ink, origin: .device(device), startedAt: Captures.base,
            endedAt: Captures.base, textOrigin: .recognised, processingOwner: device, state: .ink(.recognising))
        let fetch = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [
                replica.incoming(.note(Note(id: note, createdAt: Captures.base))),
                replica.incoming(.segment(voice, assetUpload: nil)), replica.incoming(.segment(ink, assetUpload: nil)),
            ],
            fetch: fetch, generation: replica.generation)
        let drafts = [
            Job(id: .transcribe(of: voiceID), segmentID: voiceID, kind: .transcribe),
            Job(id: .clean(of: voiceID), segmentID: voiceID, kind: .clean),
            Job(id: replica.captures.ids.make(), segmentID: inkID, kind: .recognise),
        ]
        func start(_ draft: Job) async throws -> Job {
            var job = try await replica.notes.saveJob(draft)
            job.state = .running
            return try await replica.notes.saveJob(job)
        }
        let oldTranscribe = try await start(drafts[0])
        let oldClean = try await start(drafts[1])
        let oldRecognise = try await start(drafts[2])
        let another: DeviceID = replica.captures.ids.make()
        let recognition = InkRecognition(
            text: "Stale synthetic recognition",
            provenance: RecognitionProvenance(engineVersion: 1, language: "en", osBuild: "synthetic"))
        for (generation, owner) in [(1, another), (2, device)] {
            voice.processingOwner = owner
            voice.ownerGeneration = generation
            ink.processingOwner = owner
            ink.ownerGeneration = generation
            _ = try await replica.sync.applyFetchedBatch(
                [
                    replica.incoming(.segment(voice, assetUpload: nil), minute: Double(generation)),
                    replica.incoming(.segment(ink, assetUpload: nil), minute: Double(generation)),
                ],
                fetch: fetch, generation: replica.generation)
            await expectFailure(.revisionStale) { try await replica.notes.applyRecognition(recognition, to: inkID) }
        }
        #expect(try await replica.notes.jobs(for: nil).isEmpty)
        let transcription = TranscriptionRun(
            startsAt: .zero, pieces: [TranscriptPiece(text: "Fresh transcript", range: .zero..<(.seconds(1)))],
            resumeAt: nil,
            provenance: TranscriptionProvenance(engine: "synthetic", locale: "en", osBuild: "synthetic"))
        let cleanup = CleanupResult(
            outcome: .cleaned(body: "Fresh cleanup"), title: nil,
            provenance: CleanupProvenance(osBuild: "synthetic"), modelName: "synthetic")
        await expectFailure(.revisionStale) {
            try await port.appendTranscript(transcription, to: voiceID, job: oldTranscribe.id)
        }
        await expectFailure(.revisionStale) { try await port.applyCleanup(cleanup, to: voiceID) }
        await expectFailure(.revisionStale) { try await port.applyRecognition(recognition, to: inkID) }

        var retries: [Job] = []
        for draft in drafts {
            var failed = try await replica.notes.saveJob(draft)
            failed.state = .failed("synthetic_failure")
            var retry = try await replica.notes.saveJob(failed)
            retry.state = .queued
            retries.append(retry)
        }
        await expectFailure(.revisionStale) {
            try await port.appendTranscript(transcription, to: voiceID, job: oldTranscribe.id)
        }
        await expectFailure(.revisionStale) { try await port.applyCleanup(cleanup, to: voiceID) }
        await expectFailure(.revisionStale) { try await port.applyRecognition(recognition, to: inkID) }

        let transcribe = try await start(retries[0])
        let clean = try await start(retries[1])
        let recognise = try await start(retries[2])
        #expect(transcribe.revision > oldTranscribe.revision)
        #expect(clean.revision > oldClean.revision)
        #expect(recognise.revision > oldRecognise.revision)

        await expectFailure(.revisionStale) {
            try await replica.notes.appendTranscript(transcription, to: voiceID, execution: oldTranscribe)
        }
        await expectFailure(.revisionStale) {
            try await replica.notes.applyCleanup(cleanup, to: voiceID, execution: oldClean)
        }
        await expectFailure(.revisionStale) {
            try await replica.notes.applyRecognition(recognition, to: inkID, execution: oldRecognise)
        }
        await expectFailure(.revisionStale) { try await replica.notes.saveJob(oldTranscribe) }
        #expect(try await replica.notes.segment(voiceID)?.segment.rawTranscript == nil)
        #expect(try await replica.notes.segment(inkID)?.segment.text.isEmpty == true)

        let appended: SegmentRead
        let cleaned: CleanupApplied
        let recognised: SegmentRead
        let freshRecognition = InkRecognition(text: "Fresh recognition", provenance: recognition.provenance)
        if usePort {
            appended = try await port.appendTranscript(transcription, to: voiceID, job: transcribe.id)
            cleaned = try await port.applyCleanup(cleanup, to: voiceID)
            recognised = try await port.applyRecognition(freshRecognition, to: inkID)
        } else {
            appended = try await replica.notes.appendTranscript(transcription, to: voiceID, execution: transcribe)
            cleaned = try await replica.notes.applyCleanup(cleanup, to: voiceID, execution: clean)
            recognised = try await replica.notes.applyRecognition(freshRecognition, to: inkID, execution: recognise)
        }
        #expect(appended.segment.rawTranscript == "Fresh transcript")
        #expect(cleaned.segment.segment.text == "Fresh cleanup")
        #expect(recognised.segment.text == "Fresh recognition")
        for var job in [clean, recognise] {
            job.state = .done
            #expect(try await replica.notes.saveJob(job).state == .done)
        }
    }
}
