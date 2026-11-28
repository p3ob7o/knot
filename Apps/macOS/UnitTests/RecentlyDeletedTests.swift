import Foundation
import KnotCore
import KnotUI
import Testing

#if DEBUG || KNOT_FAKES
    import KnotFakes

    @MainActor
    struct RecentlyDeletedTests {
        @Test(arguments: [false, true])
        func restoringAnItemClearsOnlyItsUndoOffer(deleteSegment: Bool) async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let announcer = RecordingAnnouncer()
            let deleted = RecentlyDeletedViewModel(environment: environment, announcer: announcer)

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
            await deleted.refresh()
            try #require(note.undoOffer == offer)

            await note.dismissRestoredDeletionUndo(in: environment.notes)
            #expect(note.undoOffer == offer)
            await deleted.restore(target)
            #expect(deleted.notice == .restored)
            await note.dismissRestoredDeletionUndo(in: environment.notes)
            await otherNote.dismissRestoredDeletionUndo(in: environment.notes)
            #expect(note.undoOffer == nil)
            #expect(otherNote.undoOffer == .deletedNote(otherReceipt.noteID))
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
#endif
