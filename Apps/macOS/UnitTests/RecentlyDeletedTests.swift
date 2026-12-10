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
        func sidebarDeletionOfOpenNoteClosesItAndKeepsItsUndoInTheSidebar() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic open note", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            let deletion = SidebarNoteDeletion()
            var commits = 0
            var closes = 0

            // The explicit detail selection is known even before its first read.
            await deletion.delete(
                id, detail: detail,
                commitEdits: {
                    commits += 1
                    return true
                },
                closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })

            #expect(commits == 1)
            #expect(closes == 1)
            #expect(deletion.model === detail)
            #expect(detail.isClosed)
            #expect(!detail.isDeletedElsewhere)
            #expect(deletion.model?.undoOffer == .deletedNote(id))
            #expect(try await environment.notes.note(id)?.note.deletedAt != nil)

            // The deleted note's view goes away, which ends its capture: the undo offer stays.
            detail.endCapture()
            await detail.settle()
            #expect(detail.undoOffer == .deletedNote(id))
            #expect(detail.problem == nil)

            try #require(deletion.model).undo()
            await detail.settle()
            #expect(!detail.isClosed)
            #expect(detail.record?.isShown == true)
            #expect(detail.undoOffer == nil)
            #expect(detail.problem == nil)
        }

        @Test
        func sidebarDeletionOfOpenNoteThatTheStoreRefusesLeavesItOpen() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic open note", in: environment, context: context).noteID
            environment.notes = RefuseDeleteStore(notes: environment.notes)
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var closes = 0

            await deletion.delete(
                id, detail: detail, closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })

            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(!detail.isClosed)
            guard case .actionRefused(let code) = detail.problem else {
                Issue.record("The refused delete shows no problem.")
                return
            }
            #expect(code == KnotError.portUnavailable.code)
            #expect(detail.undoOffer == nil)
            #expect(detail.record?.isShown == true)
        }

        @Test
        func sidebarDeletionOfOpenNoteSavesItsDraftFirst() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic open note", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var closes = 0

            detail.fieldChanged("Synthetic draft line")
            await deletion.delete(
                id, detail: detail, closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })

            #expect(closes == 1)
            #expect(deletion.model === detail)
            #expect(detail.isClosed)
            #expect(detail.typedCapture == nil)
            #expect(detail.fieldText.isEmpty)
            #expect(detail.undoOffer == .deletedNote(id))
            let deleted = try #require(try await environment.notes.note(id))
            #expect(deleted.note.deletedAt != nil)
            #expect(deleted.liveSegments.count == 2)
        }

        @Test
        func sidebarDeletionOfOpenNoteWhoseDraftCannotSaveRefuses() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic open note", in: environment, context: context).noteID
            // No engine takes the typed capture, so the field's text cannot be saved.
            environment.engine = UnavailableCaptureEngine()
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var closes = 0

            detail.fieldChanged("Synthetic draft that cannot save")
            await deletion.delete(
                id, detail: detail, closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })

            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(!detail.isClosed)
            #expect(detail.fieldText == "Synthetic draft that cannot save")
            guard case .couldNotSave = detail.problem else {
                Issue.record("The unsaved draft shows no problem.")
                return
            }
            #expect(detail.undoOffer == nil)
            #expect(try await environment.notes.note(id)?.isShown == true)
        }

        @Test
        func sidebarDeletionOfOpenNoteWaitsForAnEndInFlight() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic open note", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var commits = 0
            var closes = 0

            detail.fieldChanged("Synthetic line being ended")
            detail.endCapture()
            try #require(detail.isEnding)
            await deletion.delete(
                id, detail: detail,
                commitEdits: {
                    commits += 1
                    return true
                },
                closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })
            await detail.settle()

            #expect(commits == 0)
            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(!detail.isClosed)
            #expect(detail.undoOffer == nil)
            #expect(try await environment.notes.note(id)?.isShown == true)
        }

        @Test
        func sidebarDeletionOfTheNoteOnTheCaptureSurfaceClearsIt() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
                announcer: RecordingAnnouncer())
            detail.fieldChanged("Synthetic captured line")
            detail.endCapture()
            await detail.settle()
            let id = try #require(detail.noteID)
            try #require(detail.mode == .capture)
            let deletion = SidebarNoteDeletion()
            var closes = 0

            await deletion.delete(
                id, detail: detail, closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The capture surface shows the note already.")
                    return detail
                })

            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(!detail.isClosed)
            #expect(detail.record == nil)
            #expect(detail.items.isEmpty)
            #expect(detail.undoOffer == .deletedNote(id))
            #expect(try await environment.notes.note(id)?.note.deletedAt != nil)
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

            var closes = 0
            await deletion.delete(
                rowID, detail: detail, closeOpenNote: { closes += 1 },
                makeModel: {
                    NoteViewModel(
                        environment: environment, context: context, surface: .macWindow, opening: rowID,
                        announcer: RecordingAnnouncer())
                })

            #expect(closes == 0)
            let model = try #require(deletion.model)
            #expect(model !== detail)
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
        func sidebarDeletionOfOpenNoteKeepsItOpenWhenEditorCommitProducesAConflict() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let receipt = try await record("Synthetic note with concurrent edit", in: environment, context: context)
            let id = receipt.noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            // Begin a title edit, then advance the note's revision elsewhere so committing conflicts.
            detail.beginEditingTitle()
            _ = try await environment.notes.setTitle("Remote synthetic title", of: id, ifRevision: nil)
            let deletion = SidebarNoteDeletion()
            var closes = 0

            await deletion.delete(
                id, detail: detail,
                commitEdits: {
                    detail.setTitle("Local synthetic title")
                    return true
                },
                closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })

            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(!detail.isClosed)
            #expect(detail.editConflict(for: .title)?.draft == "Local synthetic title")
            #expect(detail.undoOffer == nil)
            #expect(try await environment.notes.note(id)?.isShown == true)
        }

        @Test
        func sidebarDeletionOfOpenNoteRefusesWhenEditorWillNotEndEditing() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic note in active editor", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var closes = 0

            await deletion.delete(
                id, detail: detail, commitEdits: { false }, closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })

            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(!detail.isClosed)
            #expect(try await environment.notes.note(id)?.isShown == true)
        }

        @Test
        func sidebarUndoClearsWhenDetailStartsTypingOrRecording() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic note to delete", in: environment, context: context).noteID
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()

            await deletion.delete(id, detail: detail, makeModel: { detail })
            #expect(deletion.model === detail)
            #expect(detail.undoOffer == .deletedNote(id))

            // Idle detail state keeps the Undo offer alive.
            deletion.dismissForDetailActivity(fieldText: "", typedCapture: nil, recording: .idle)
            #expect(deletion.model === detail)

            // The first keystroke on the new blank capture surface dismisses the sidebar Undo.
            deletion.dismissForDetailActivity(fieldText: "A", typedCapture: nil, recording: .idle)
            #expect(deletion.model == nil)
            #expect(detail.undoOffer == nil)
        }

        @Test
        func dismissingDuringInFlightOpenNoteDeleteDoesNotResurrectUndo() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic note closed mid-delete", in: environment, context: context).noteID
            let gated = GatedDeleteNoteStore(notes: environment.notes, gatedID: id)
            environment.notes = gated
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var closes = 0

            let deleting = Task {
                await deletion.delete(
                    id, detail: detail, closeOpenNote: { closes += 1 }, makeModel: { detail })
            }
            await gated.waitUntilDeleting()

            // Simulates closing the window while the store delete is still pending.
            deletion.dismiss()
            await gated.release()
            await deleting.value

            #expect(closes == 1)
            #expect(deletion.model == nil)
            #expect(detail.isClosed)
            #expect(detail.undoOffer == nil)
        }

        @Test
        func dismissingDuringInFlightOtherNoteDeleteDoesNotResurrectUndo() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let openID = try await record("Synthetic open note", in: environment, context: context).noteID
            let rowID = try await record("Synthetic other note closed mid-delete", in: environment, context: context)
                .noteID
            let gated = GatedDeleteNoteStore(notes: environment.notes, gatedID: rowID)
            environment.notes = gated
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: openID,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var created: NoteViewModel?

            let deleting = Task {
                await deletion.delete(
                    rowID, detail: detail,
                    makeModel: {
                        let model = NoteViewModel(
                            environment: environment, context: context, surface: .macWindow, opening: rowID,
                            announcer: RecordingAnnouncer())
                        created = model
                        return model
                    })
            }
            await gated.waitUntilDeleting()

            deletion.dismiss()
            await gated.release()
            await deleting.value

            #expect(deletion.model == nil)
            #expect(created?.undoOffer == nil)
        }

        @Test
        func sidebarDeletionOfOpenNotePreservesPriorEditorFailure() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic note with failed title edit", in: environment, context: context)
                .noteID
            let store = ConfigurableFailureStore(notes: environment.notes)
            await store.setFailTitle(true)
            environment.notes = store
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()

            // Title loses focus before Delete is chosen and its write fails without a conflict.
            detail.beginEditingTitle()
            detail.setTitle("Synthetic edited title")
            await detail.settle()
            try #require(detail.editConflicts.isEmpty)
            try #require(detail.problem != nil)

            let deletion = SidebarNoteDeletion()
            var closes = 0
            await deletion.delete(
                id, detail: detail, closeOpenNote: { closes += 1 },
                makeModel: {
                    Issue.record("The selected note already has a model.")
                    return detail
                })

            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(!detail.isClosed)
            #expect(detail.problem != nil)
            #expect(try await environment.notes.note(id)?.isShown == true)
        }

        @Test
        func retryingFailedOpenNoteDeleteSucceedsOnceStoreRecovers() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic note for delete retry", in: environment, context: context).noteID
            let store = ConfigurableFailureStore(notes: environment.notes)
            await store.setFailDelete(true)
            environment.notes = store
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var closes = 0

            await deletion.delete(id, detail: detail, closeOpenNote: { closes += 1 }, makeModel: { detail })
            #expect(closes == 0)
            #expect(detail.problem != nil)
            #expect(!detail.isClosed)

            await store.setFailDelete(false)
            await deletion.delete(id, detail: detail, closeOpenNote: { closes += 1 }, makeModel: { detail })
            #expect(closes == 1)
            #expect(detail.isClosed)
            #expect(detail.problem == nil)
            #expect(deletion.model === detail)
            #expect(deletion.model?.undoOffer == .deletedNote(id))
        }

        @Test
        func inFlightOpenNoteDeleteMarksDeletingNoteAndProtectsUnsavedInput() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let id = try await record("Synthetic note with in-flight delete", in: environment, context: context).noteID
            let gated = GatedDeleteNoteStore(notes: environment.notes, gatedID: id)
            environment.notes = gated
            environment.engine = UnavailableCaptureEngine()
            let detail = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: id,
                announcer: RecordingAnnouncer())
            await detail.refresh()
            let deletion = SidebarNoteDeletion()
            var closes = 0

            let deleting = Task {
                await deletion.delete(
                    id, detail: detail, closeOpenNote: { closes += 1 }, makeModel: { detail })
            }
            await gated.waitUntilDeleting()
            #expect(deletion.deletingNote == id)

            // Even if text reaches the model while delete is suspended and cannot save,
            // completion must not close the view and discard the unsaved draft.
            detail.fieldChanged("Synthetic text entered mid-delete")
            await gated.release()
            await deleting.value

            #expect(deletion.deletingNote == nil)
            #expect(closes == 0)
            #expect(deletion.model == nil)
            #expect(detail.fieldText == "Synthetic text entered mid-delete")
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

    /// Forwards every call to `notes`, except that deleting a note is refused.
    private struct RefuseDeleteStore: NoteStore {
        let notes: any NoteStore

        func delete(_ target: StoreTarget) async throws(KnotError) -> StoreCursor {
            if case .note = target { throw .portUnavailable }
            return try await notes.delete(target)
        }

        func cursor() async throws(KnotError) -> StoreCursor { try await notes.cursor() }
        func changeSignals() -> AsyncStream<StoreCursor> { notes.changeSignals() }
        func predictPlacement(_ request: AppendRequest, kind: SegmentKind, surface: CaptureSurface)
            async throws(KnotError) -> AppendDecision
        { try await notes.predictPlacement(request, kind: kind, surface: surface) }
        func ingest(_ capture: NewCapture) async throws(KnotError) -> IngestResult { try await notes.ingest(capture) }
        func recordKeptItem(_ item: KeptInboxItem) async throws(KnotError) -> IngestResult {
            try await notes.recordKeptItem(item)
        }
        func record(_ capture: NewCapture) async throws(KnotError) -> CaptureReceipt { try await notes.record(capture) }
        func checkpoint(_ checkpoint: CaptureCheckpoint) async throws(KnotError) -> CheckpointResult {
            try await notes.checkpoint(checkpoint)
        }
        func end(_ end: CaptureEnd) async throws(KnotError) -> CaptureReceipt { try await notes.end(end) }
        func openCaptures() async throws(KnotError) -> [Capture] { try await notes.openCaptures() }
        func capture(_ id: CaptureID) async throws(KnotError) -> Capture? { try await notes.capture(id) }
        func note(_ id: NoteID) async throws(KnotError) -> NoteRecord? { try await notes.note(id) }
        func segment(_ id: SegmentID) async throws(KnotError) -> SegmentRead? { try await notes.segment(id) }
        func asset(_ id: AssetID) async throws(KnotError) -> Asset? { try await notes.asset(id) }
        func stream(after position: StreamPosition?, limit: Int) async throws(KnotError) -> StreamPage {
            try await notes.stream(after: position, limit: limit)
        }
        func search(_ query: String, limit: Int) async throws(KnotError) -> [NoteID] {
            try await notes.search(query, limit: limit)
        }
        func recentlyDeleted() async throws(KnotError) -> [DeletedItem] { try await notes.recentlyDeleted() }
        func changes(after cursor: StoreCursor?, limit: Int) async throws(KnotError) -> ChangePage {
            try await notes.changes(after: cursor, limit: limit)
        }
        func replaceText(_ replacement: TextReplacement) async throws(KnotError) -> TextReplacementResult {
            try await notes.replaceText(replacement)
        }
        func setTitle(_ title: String?, of note: NoteID, ifRevision: StampedRevision?) async throws(KnotError)
            -> NoteRead
        { try await notes.setTitle(title, of: note, ifRevision: ifRevision) }
        func restore(_ target: RestoreTarget) async throws(KnotError) -> StoreCursor { try await notes.restore(target) }
        func clearArrivalMarks(in note: NoteID) async throws(KnotError) { try await notes.clearArrivalMarks(in: note) }
        func move(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveResult {
            try await notes.move(segment, from: note)
        }
        func returnToFormerNote(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveOutcome {
            try await notes.returnToFormerNote(segment, from: note)
        }
        func setState(_ state: SegmentState, of segment: SegmentID) async throws(KnotError) -> SegmentRead {
            try await notes.setState(state, of: segment)
        }
        func appendTranscript(_ run: TranscriptionRun, to segment: SegmentID, job: JobID) async throws(KnotError)
            -> SegmentRead
        { try await notes.appendTranscript(run, to: segment, job: job) }
        func applyCleanup(_ result: CleanupResult, to segment: SegmentID) async throws(KnotError)
            -> CleanupApplied
        { try await notes.applyCleanup(result, to: segment) }
        @discardableResult
        func saveJob(_ job: Job) async throws(KnotError) -> Job { try await notes.saveJob(job) }
        func jobs(for segment: SegmentID?) async throws(KnotError) -> [Job] { try await notes.jobs(for: segment) }
        func purge(before date: Date) async throws(KnotError) -> PurgeResult { try await notes.purge(before: date) }
        func removeRecording(of segment: SegmentID) async throws(KnotError) -> Asset {
            try await notes.removeRecording(of: segment)
        }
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

    /// Suspends `delete(.note(gatedID))` until the test releases it, forwarding all other calls.
    private actor GatedDeleteNoteStore: NoteStore {
        private let notes: any NoteStore
        private let gatedID: NoteID
        private var entered = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        init(notes: any NoteStore, gatedID: NoteID) {
            self.notes = notes
            self.gatedID = gatedID
        }

        func waitUntilDeleting() async {
            if entered { return }
            await withCheckedContinuation { enteredWaiters.append($0) }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters = []
            for waiter in waiters { waiter.resume() }
        }

        func delete(_ target: StoreTarget) async throws(KnotError) -> StoreCursor {
            if case .note(gatedID) = target {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters = []
                for waiter in waiters { waiter.resume() }
                if !released {
                    await withCheckedContinuation { releaseWaiters.append($0) }
                }
            }
            return try await notes.delete(target)
        }

        func cursor() async throws(KnotError) -> StoreCursor { try await notes.cursor() }
        nonisolated func changeSignals() -> AsyncStream<StoreCursor> { notes.changeSignals() }
        func predictPlacement(_ request: AppendRequest, kind: SegmentKind, surface: CaptureSurface)
            async throws(KnotError) -> AppendDecision
        { try await notes.predictPlacement(request, kind: kind, surface: surface) }
        func ingest(_ capture: NewCapture) async throws(KnotError) -> IngestResult { try await notes.ingest(capture) }
        func recordKeptItem(_ item: KeptInboxItem) async throws(KnotError) -> IngestResult {
            try await notes.recordKeptItem(item)
        }
        func record(_ capture: NewCapture) async throws(KnotError) -> CaptureReceipt { try await notes.record(capture) }
        func checkpoint(_ checkpoint: CaptureCheckpoint) async throws(KnotError) -> CheckpointResult {
            try await notes.checkpoint(checkpoint)
        }
        func end(_ end: CaptureEnd) async throws(KnotError) -> CaptureReceipt { try await notes.end(end) }
        func openCaptures() async throws(KnotError) -> [Capture] { try await notes.openCaptures() }
        func capture(_ id: CaptureID) async throws(KnotError) -> Capture? { try await notes.capture(id) }
        func note(_ id: NoteID) async throws(KnotError) -> NoteRecord? { try await notes.note(id) }
        func segment(_ id: SegmentID) async throws(KnotError) -> SegmentRead? { try await notes.segment(id) }
        func asset(_ id: AssetID) async throws(KnotError) -> Asset? { try await notes.asset(id) }
        func stream(after position: StreamPosition?, limit: Int) async throws(KnotError) -> StreamPage {
            try await notes.stream(after: position, limit: limit)
        }
        func search(_ query: String, limit: Int) async throws(KnotError) -> [NoteID] {
            try await notes.search(query, limit: limit)
        }
        func recentlyDeleted() async throws(KnotError) -> [DeletedItem] { try await notes.recentlyDeleted() }
        func changes(after cursor: StoreCursor?, limit: Int) async throws(KnotError) -> ChangePage {
            try await notes.changes(after: cursor, limit: limit)
        }
        func replaceText(_ replacement: TextReplacement) async throws(KnotError) -> TextReplacementResult {
            try await notes.replaceText(replacement)
        }
        func setTitle(_ title: String?, of note: NoteID, ifRevision: StampedRevision?) async throws(KnotError)
            -> NoteRead
        { try await notes.setTitle(title, of: note, ifRevision: ifRevision) }
        func restore(_ target: RestoreTarget) async throws(KnotError) -> StoreCursor { try await notes.restore(target) }
        func clearArrivalMarks(in note: NoteID) async throws(KnotError) { try await notes.clearArrivalMarks(in: note) }
        func move(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveResult {
            try await notes.move(segment, from: note)
        }
        func returnToFormerNote(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveOutcome {
            try await notes.returnToFormerNote(segment, from: note)
        }
        func setState(_ state: SegmentState, of segment: SegmentID) async throws(KnotError) -> SegmentRead {
            try await notes.setState(state, of: segment)
        }
        func appendTranscript(_ run: TranscriptionRun, to segment: SegmentID, job: JobID) async throws(KnotError)
            -> SegmentRead
        { try await notes.appendTranscript(run, to: segment, job: job) }
        func applyCleanup(_ result: CleanupResult, to segment: SegmentID) async throws(KnotError)
            -> CleanupApplied
        { try await notes.applyCleanup(result, to: segment) }
        @discardableResult
        func saveJob(_ job: Job) async throws(KnotError) -> Job { try await notes.saveJob(job) }
        func jobs(for segment: SegmentID?) async throws(KnotError) -> [Job] { try await notes.jobs(for: segment) }
        func purge(before date: Date) async throws(KnotError) -> PurgeResult { try await notes.purge(before: date) }
        func removeRecording(of segment: SegmentID) async throws(KnotError) -> Asset {
            try await notes.removeRecording(of: segment)
        }
    }

    /// Forwards every call to `notes`, with toggleable failures on `setTitle` and note `delete`.
    private actor ConfigurableFailureStore: NoteStore {
        private let notes: any NoteStore
        private var failTitle = false
        private var failDelete = false

        init(notes: any NoteStore) { self.notes = notes }

        func setFailTitle(_ value: Bool) { failTitle = value }
        func setFailDelete(_ value: Bool) { failDelete = value }

        func setTitle(_ title: String?, of note: NoteID, ifRevision: StampedRevision?) async throws(KnotError)
            -> NoteRead
        {
            if failTitle { throw .portUnavailable }
            return try await notes.setTitle(title, of: note, ifRevision: ifRevision)
        }

        func delete(_ target: StoreTarget) async throws(KnotError) -> StoreCursor {
            if failDelete, case .note = target { throw .portUnavailable }
            return try await notes.delete(target)
        }

        func cursor() async throws(KnotError) -> StoreCursor { try await notes.cursor() }
        nonisolated func changeSignals() -> AsyncStream<StoreCursor> { notes.changeSignals() }
        func predictPlacement(_ request: AppendRequest, kind: SegmentKind, surface: CaptureSurface)
            async throws(KnotError) -> AppendDecision
        { try await notes.predictPlacement(request, kind: kind, surface: surface) }
        func ingest(_ capture: NewCapture) async throws(KnotError) -> IngestResult { try await notes.ingest(capture) }
        func recordKeptItem(_ item: KeptInboxItem) async throws(KnotError) -> IngestResult {
            try await notes.recordKeptItem(item)
        }
        func record(_ capture: NewCapture) async throws(KnotError) -> CaptureReceipt { try await notes.record(capture) }
        func checkpoint(_ checkpoint: CaptureCheckpoint) async throws(KnotError) -> CheckpointResult {
            try await notes.checkpoint(checkpoint)
        }
        func end(_ end: CaptureEnd) async throws(KnotError) -> CaptureReceipt { try await notes.end(end) }
        func openCaptures() async throws(KnotError) -> [Capture] { try await notes.openCaptures() }
        func capture(_ id: CaptureID) async throws(KnotError) -> Capture? { try await notes.capture(id) }
        func note(_ id: NoteID) async throws(KnotError) -> NoteRecord? { try await notes.note(id) }
        func segment(_ id: SegmentID) async throws(KnotError) -> SegmentRead? { try await notes.segment(id) }
        func asset(_ id: AssetID) async throws(KnotError) -> Asset? { try await notes.asset(id) }
        func stream(after position: StreamPosition?, limit: Int) async throws(KnotError) -> StreamPage {
            try await notes.stream(after: position, limit: limit)
        }
        func search(_ query: String, limit: Int) async throws(KnotError) -> [NoteID] {
            try await notes.search(query, limit: limit)
        }
        func recentlyDeleted() async throws(KnotError) -> [DeletedItem] { try await notes.recentlyDeleted() }
        func changes(after cursor: StoreCursor?, limit: Int) async throws(KnotError) -> ChangePage {
            try await notes.changes(after: cursor, limit: limit)
        }
        func replaceText(_ replacement: TextReplacement) async throws(KnotError) -> TextReplacementResult {
            try await notes.replaceText(replacement)
        }
        func restore(_ target: RestoreTarget) async throws(KnotError) -> StoreCursor { try await notes.restore(target) }
        func clearArrivalMarks(in note: NoteID) async throws(KnotError) { try await notes.clearArrivalMarks(in: note) }
        func move(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveResult {
            try await notes.move(segment, from: note)
        }
        func returnToFormerNote(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveOutcome {
            try await notes.returnToFormerNote(segment, from: note)
        }
        func setState(_ state: SegmentState, of segment: SegmentID) async throws(KnotError) -> SegmentRead {
            try await notes.setState(state, of: segment)
        }
        func appendTranscript(_ run: TranscriptionRun, to segment: SegmentID, job: JobID) async throws(KnotError)
            -> SegmentRead
        { try await notes.appendTranscript(run, to: segment, job: job) }
        func applyCleanup(_ result: CleanupResult, to segment: SegmentID) async throws(KnotError)
            -> CleanupApplied
        { try await notes.applyCleanup(result, to: segment) }
        @discardableResult
        func saveJob(_ job: Job) async throws(KnotError) -> Job { try await notes.saveJob(job) }
        func jobs(for segment: SegmentID?) async throws(KnotError) -> [Job] { try await notes.jobs(for: segment) }
        func purge(before date: Date) async throws(KnotError) -> PurgeResult { try await notes.purge(before: date) }
        func removeRecording(of segment: SegmentID) async throws(KnotError) -> Asset {
            try await notes.removeRecording(of: segment)
        }
    }
#endif
