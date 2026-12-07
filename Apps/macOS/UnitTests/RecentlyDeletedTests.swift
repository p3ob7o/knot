import Foundation
import KnotCore
import KnotUI
import Testing

#if DEBUG || KNOT_FAKES
    import KnotFakes

    @MainActor
    struct RecentlyDeletedTests {
        @Test(arguments: [false, true])
        func restoringAnItemClearsOnlyItsUndoOfferEvenWhenRefreshFails(deleteSegment: Bool) async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let announcer = RecordingAnnouncer()

            let receipt = try await record("Synthetic item to restore", in: environment, context: context)
            let otherReceipt = try await record("Synthetic item to leave deleted", in: environment, context: context)
            let note = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: receipt.noteID,
                announcer: announcer)
            let otherNote = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: otherReceipt.noteID,
                announcer: announcer)
            await note.refresh()
            await otherNote.refresh()

            let target: RestoreTarget
            let offer: UndoOffer
            if deleteSegment {
                let segment = try #require(receipt.segmentIDs.first)
                note.delete(segment)
                target = .segment(segment)
                offer = .deletedSegment(segment)
            } else {
                note.deleteNote()
                target = .note(receipt.noteID)
                offer = .deletedNote(receipt.noteID)
            }
            otherNote.deleteNote()
            await note.settle()
            await otherNote.settle()

            var restoreEnvironment = environment
            restoreEnvironment.notes = RestoreThenFailReadStore(notes: environment.notes)
            let deleted = RecentlyDeletedUndo.makeModel(environment: restoreEnvironment, announcer: announcer) {
                [note, otherNote]
            }
            await deleted.refresh()
            try #require(note.undoOffer == offer)
            try #require(deleted.items.contains { $0.id == target })

            await deleted.restore(target)
            #expect(deleted.notice == .restored)
            #expect(deleted.problem?.code == KnotError.portUnavailable.code)
            #expect(!deleted.items.contains { $0.id == target })
            #expect(note.undoOffer == nil)
            #expect(otherNote.undoOffer == .deletedNote(otherReceipt.noteID))
        }

        @Test
        func sidebarDeletionOfOpenNoteUsesTheDetailModel() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic open note", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            let deletion = SidebarNoteDeletion()

            // The explicit detail selection is known even before its first read.
            await deletion.delete(id, detail: detail) {
                Issue.record("The selected note already has a model.")
                return detail
            }

            #expect(deletion.model == nil)
            #expect(detail.isClosed)
            #expect(!detail.isDeletedElsewhere)
            #expect(detail.undoOffer == .deletedNote(id))
            detail.undo()
            await detail.settle()
            #expect(!detail.isClosed)
            #expect(detail.record?.isShown == true)
            #expect(detail.undoOffer == nil)
        }

        @Test(arguments: [false, true])
        func sidebarDeletionOfAnotherNoteLeavesTheDetailOpen(restoreFromList: Bool) async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let openID = try await record("Synthetic open note", in: environment, context: context).noteID
            let rowID = try await record("Synthetic sidebar note", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: openID,
                announcer: RecordingAnnouncer())
            let deletion = SidebarNoteDeletion()
            await detail.refresh()

            await deletion.delete(rowID, detail: detail) {
                NoteViewModel(
                    environment: environment, context: context, surface: .macWindow, opening: rowID,
                    announcer: RecordingAnnouncer())
            }

            let model = try #require(deletion.model)
            #expect(model.undoOffer == .deletedNote(rowID))
            #expect(try await environment.notes.note(rowID)?.note.deletedAt != nil)
            if restoreFromList {
                let recentlyDeleted = RecentlyDeletedUndo.makeModel(environment: environment) {
                    [detail, deletion.model].compactMap { $0 }
                }
                await recentlyDeleted.refresh()
                await recentlyDeleted.restore(.note(rowID))
                #expect(recentlyDeleted.notice == .restored)
            } else {
                model.undo()
                await model.settle()
            }
            #expect(model.undoOffer == nil)
            #expect(try await environment.notes.note(rowID)?.isShown == true)
            #expect(detail.noteID == openID)
            #expect(!detail.isClosed)
            #expect(!detail.isDeletedElsewhere)
            #expect(detail.undoOffer == nil)
        }

        @Test
        func sidebarUndoClearsOnRemoteRestoreAndNavigation() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let openID = try await record("Open note", in: environment, context: context).noteID
            let firstRow = try await record("Restored remotely", in: environment, context: context).noteID
            let secondRow = try await record("Dismissed by navigation", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: openID,
                announcer: RecordingAnnouncer())
            let deletion = SidebarNoteDeletion()

            await deletion.delete(firstRow, detail: detail) {
                NoteViewModel(
                    environment: environment, context: context, surface: .macWindow, opening: firstRow,
                    announcer: RecordingAnnouncer())
            }
            #expect(deletion.model?.undoOffer == .deletedNote(firstRow))

            // Remote restore bypasses RecentlyDeletedUndo; reconciliation clears the stale offer.
            _ = try await environment.notes.restore(.note(firstRow))
            await deletion.reconcile(using: environment.notes)
            #expect(deletion.model == nil)

            await deletion.delete(secondRow, detail: detail) {
                NoteViewModel(
                    environment: environment, context: context, surface: .macWindow, opening: secondRow,
                    announcer: RecordingAnnouncer())
            }
            #expect(deletion.model?.undoOffer == .deletedNote(secondRow))
            deletion.dismiss()
            #expect(deletion.model == nil)
        }

        @Test
        func staleReconcileDoesNotDismissUndoForAnotherNote() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let openID = try await record("Open note", in: environment, context: context).noteID
            let firstRow = try await record("First deleted row", in: environment, context: context).noteID
            let secondRow = try await record("Second deleted row", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: openID,
                announcer: RecordingAnnouncer())
            let deletion = SidebarNoteDeletion()

            await deletion.delete(firstRow, detail: detail) {
                NoteViewModel(
                    environment: environment, context: context, surface: .macWindow, opening: firstRow,
                    announcer: RecordingAnnouncer())
            }
            #expect(deletion.model?.undoOffer == .deletedNote(firstRow))

            // Restore firstRow so a stale read for it would dismiss its own Undo offer.
            _ = try await environment.notes.restore(.note(firstRow))
            let gated = GatedNoteReadStore(notes: environment.notes, gatedID: firstRow)
            let reconciling = Task { await deletion.reconcile(using: gated) }
            await gated.waitUntilReading()

            // Deleting secondRow replaces the sidebar Undo model while firstRow's read is in flight.
            await deletion.delete(secondRow, detail: detail) {
                NoteViewModel(
                    environment: environment, context: context, surface: .macWindow, opening: secondRow,
                    announcer: RecordingAnnouncer())
            }
            #expect(deletion.model?.undoOffer == .deletedNote(secondRow))

            await gated.release()
            await reconciling.value
            #expect(deletion.model?.undoOffer == .deletedNote(secondRow))
        }

        @Test
        func settingsObservesRecentlyDeletedOnlyWhenNoSheetObservesIt() {
            #expect(
                MacRecentlyDeletedObservation.observesInSettings(
                    settingsOpen: true, settingsSheetOpen: false, mainWindowSheetOpen: false))
            #expect(
                !MacRecentlyDeletedObservation.observesInSettings(
                    settingsOpen: false, settingsSheetOpen: false, mainWindowSheetOpen: false))
            #expect(
                !MacRecentlyDeletedObservation.observesInSettings(
                    settingsOpen: true, settingsSheetOpen: true, mainWindowSheetOpen: false))
            #expect(
                !MacRecentlyDeletedObservation.observesInSettings(
                    settingsOpen: true, settingsSheetOpen: false, mainWindowSheetOpen: true))
        }

        private func record(_ text: String, in environment: AppEnvironment, context: UIContext) async throws
            -> CaptureReceipt
        {
            let now = environment.clock.now()
            return try await environment.notes.record(
                NewCapture(
                    id: environment.ids.make(), kind: .typed,
                    origin: CaptureOrigin(source: .device(context.thisDevice), surface: .macWindow),
                    launchID: environment.ids.make(), placement: .newNote, startedAt: now, endedAt: now,
                    body: .text(text)))
        }
    }

    /// The restore commits, then the list and individual item reads are unavailable.
    private actor RestoreThenFailReadStore: NoteStore {
        private let notes: any NoteStore
        private var didRestore = false
        private var missing: KnotError { .portUnavailable }

        init(notes: any NoteStore) { self.notes = notes }

        func recentlyDeleted() async throws(KnotError) -> [DeletedItem] {
            guard !didRestore else { throw missing }
            return try await notes.recentlyDeleted()
        }

        func restore(_ target: RestoreTarget) async throws(KnotError) -> StoreCursor {
            let cursor = try await notes.restore(target)
            didRestore = true
            return cursor
        }

        func cursor() async throws(KnotError) -> StoreCursor { throw missing }
        nonisolated func changeSignals() -> AsyncStream<StoreCursor> { AsyncStream { $0.finish() } }
        func predictPlacement(_ request: AppendRequest, kind: SegmentKind, surface: CaptureSurface)
            async throws(KnotError) -> AppendDecision
        { throw missing }
        func ingest(_ capture: NewCapture) async throws(KnotError) -> IngestResult { throw missing }
        func recordKeptItem(_ item: KeptInboxItem) async throws(KnotError) -> IngestResult { throw missing }
        func record(_ capture: NewCapture) async throws(KnotError) -> CaptureReceipt { throw missing }
        func checkpoint(_ checkpoint: CaptureCheckpoint) async throws(KnotError) -> CheckpointResult {
            throw missing
        }
        func end(_ end: CaptureEnd) async throws(KnotError) -> CaptureReceipt { throw missing }
        func openCaptures() async throws(KnotError) -> [Capture] { throw missing }
        func capture(_ id: CaptureID) async throws(KnotError) -> Capture? { throw missing }
        func note(_ id: NoteID) async throws(KnotError) -> NoteRecord? { throw missing }
        func segment(_ id: SegmentID) async throws(KnotError) -> SegmentRead? { throw missing }
        func asset(_ id: AssetID) async throws(KnotError) -> Asset? { throw missing }
        func stream(after position: StreamPosition?, limit: Int) async throws(KnotError) -> StreamPage {
            throw missing
        }
        func search(_ query: String, limit: Int) async throws(KnotError) -> [NoteID] { throw missing }
        func changes(after cursor: StoreCursor?, limit: Int) async throws(KnotError) -> ChangePage {
            throw missing
        }
        func replaceText(_ replacement: TextReplacement) async throws(KnotError) -> TextReplacementResult {
            throw missing
        }
        func setTitle(_ title: String?, of note: NoteID, ifRevision: StampedRevision?) async throws(KnotError)
            -> NoteRead
        { throw missing }
        func delete(_ target: StoreTarget) async throws(KnotError) -> StoreCursor { throw missing }
        func clearArrivalMarks(in note: NoteID) async throws(KnotError) { throw missing }
        func move(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveResult { throw missing }
        func returnToFormerNote(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveOutcome {
            throw missing
        }
        func setState(_ state: SegmentState, of segment: SegmentID) async throws(KnotError) -> SegmentRead {
            throw missing
        }
        func appendTranscript(_ run: TranscriptionRun, to segment: SegmentID, job: JobID) async throws(KnotError)
            -> SegmentRead
        { throw missing }
        func applyCleanup(_ result: CleanupResult, to segment: SegmentID) async throws(KnotError)
            -> CleanupApplied
        { throw missing }
        @discardableResult
        func saveJob(_ job: Job) async throws(KnotError) -> Job { throw missing }
        func jobs(for segment: SegmentID?) async throws(KnotError) -> [Job] { throw missing }
        func purge(before date: Date) async throws(KnotError) -> PurgeResult { throw missing }
        func removeRecording(of segment: SegmentID) async throws(KnotError) -> Asset { throw missing }
    }

    /// Suspends `note(_:)` for one note ID until the test releases it.
    private actor GatedNoteReadStore: NoteStore {
        private let notes: any NoteStore
        private let gatedID: NoteID
        private var entered = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var missing: KnotError { .portUnavailable }

        init(notes: any NoteStore, gatedID: NoteID) {
            self.notes = notes
            self.gatedID = gatedID
        }

        func waitUntilReading() async {
            if entered { return }
            await withCheckedContinuation { enteredWaiters.append($0) }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters = []
            for waiter in waiters { waiter.resume() }
        }

        func note(_ id: NoteID) async throws(KnotError) -> NoteRecord? {
            if id == gatedID {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters = []
                for waiter in waiters { waiter.resume() }
                if !released {
                    await withCheckedContinuation { releaseWaiters.append($0) }
                }
            }
            return try await notes.note(id)
        }

        func cursor() async throws(KnotError) -> StoreCursor { throw missing }
        nonisolated func changeSignals() -> AsyncStream<StoreCursor> { AsyncStream { $0.finish() } }
        func predictPlacement(_ request: AppendRequest, kind: SegmentKind, surface: CaptureSurface)
            async throws(KnotError) -> AppendDecision
        { throw missing }
        func ingest(_ capture: NewCapture) async throws(KnotError) -> IngestResult { throw missing }
        func recordKeptItem(_ item: KeptInboxItem) async throws(KnotError) -> IngestResult { throw missing }
        func record(_ capture: NewCapture) async throws(KnotError) -> CaptureReceipt { throw missing }
        func checkpoint(_ checkpoint: CaptureCheckpoint) async throws(KnotError) -> CheckpointResult {
            throw missing
        }
        func end(_ end: CaptureEnd) async throws(KnotError) -> CaptureReceipt { throw missing }
        func openCaptures() async throws(KnotError) -> [Capture] { throw missing }
        func capture(_ id: CaptureID) async throws(KnotError) -> Capture? { throw missing }
        func segment(_ id: SegmentID) async throws(KnotError) -> SegmentRead? { throw missing }
        func asset(_ id: AssetID) async throws(KnotError) -> Asset? { throw missing }
        func stream(after position: StreamPosition?, limit: Int) async throws(KnotError) -> StreamPage {
            throw missing
        }
        func search(_ query: String, limit: Int) async throws(KnotError) -> [NoteID] { throw missing }
        func recentlyDeleted() async throws(KnotError) -> [DeletedItem] { throw missing }
        func changes(after cursor: StoreCursor?, limit: Int) async throws(KnotError) -> ChangePage {
            throw missing
        }
        func replaceText(_ replacement: TextReplacement) async throws(KnotError) -> TextReplacementResult {
            throw missing
        }
        func setTitle(_ title: String?, of note: NoteID, ifRevision: StampedRevision?) async throws(KnotError)
            -> NoteRead
        { throw missing }
        func delete(_ target: StoreTarget) async throws(KnotError) -> StoreCursor { throw missing }
        func restore(_ target: RestoreTarget) async throws(KnotError) -> StoreCursor { throw missing }
        func clearArrivalMarks(in note: NoteID) async throws(KnotError) { throw missing }
        func move(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveResult { throw missing }
        func returnToFormerNote(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveOutcome {
            throw missing
        }
        func setState(_ state: SegmentState, of segment: SegmentID) async throws(KnotError) -> SegmentRead {
            throw missing
        }
        func appendTranscript(_ run: TranscriptionRun, to segment: SegmentID, job: JobID) async throws(KnotError)
            -> SegmentRead
        { throw missing }
        func applyCleanup(_ result: CleanupResult, to segment: SegmentID) async throws(KnotError)
            -> CleanupApplied
        { throw missing }
        @discardableResult
        func saveJob(_ job: Job) async throws(KnotError) -> Job { throw missing }
        func jobs(for segment: SegmentID?) async throws(KnotError) -> [Job] { throw missing }
        func purge(before date: Date) async throws(KnotError) -> PurgeResult { throw missing }
        func removeRecording(of segment: SegmentID) async throws(KnotError) -> Asset { throw missing }
    }
#endif
