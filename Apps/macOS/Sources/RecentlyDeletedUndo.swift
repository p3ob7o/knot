import KnotCore
import KnotUI
import Observation

@MainActor
final class RecentlyDeletedUndo: Announcer {
    private weak var model: RecentlyDeletedViewModel?
    private let announcer: any Announcer
    private let noteModels: () -> [NoteViewModel]

    private init(announcer: any Announcer, noteModels: @escaping () -> [NoteViewModel]) {
        self.announcer = announcer
        self.noteModels = noteModels
    }

    static func makeModel(
        environment: AppEnvironment, announcer: any Announcer = VoiceOverAnnouncer(),
        noteModels: @escaping () -> [NoteViewModel]
    ) -> RecentlyDeletedViewModel {
        let undo = RecentlyDeletedUndo(announcer: announcer, noteModels: noteModels)
        let model = RecentlyDeletedViewModel(environment: environment, announcer: undo)
        undo.model = model
        return model
    }

    func announce(_ announcement: Announcement) {
        // The shared model announces success immediately after removing the row, while it
        // still exposes the restore target and before it refreshes the list.
        if announcement == .itemRestored, let model, let target = model.restoring,
            !model.items.contains(where: { $0.id == target })
        {
            let offer: UndoOffer?
            switch target {
            case .note(let id): offer = .deletedNote(id)
            case .segment(let id): offer = .deletedSegment(id)
            case .replacedText: offer = nil
            }
            if let offer {
                for note in noteModels() where note.undoOffer == offer { note.dismissUndo() }
            }
        }
        announcer.announce(announcement)
    }
}

/// A row deleted outside the detail column needs somewhere to show its undo offer.
@MainActor
@Observable
final class SidebarNoteDeletion {
    private(set) var model: NoteViewModel?
    /// Non-nil while the detail column's own note is being deleted, so `MainWindow` disables
    /// typing and editing in the outgoing view until the delete settles.
    private(set) var deletingNote: NoteID?
    @ObservationIgnored private var dismissGeneration: UInt64 = 0
    @ObservationIgnored private var lastFailedDelete: (note: NoteID, problem: SurfaceProblem)?

    /// Deletes note `id`. When the detail column shows it, the detail's own model deletes it,
    /// after its field editors commit and its typed capture is saved and ended: a note is never
    /// deleted under a recording, an end in flight, an edit conflict, an unresolved editor error,
    /// or text that did not save. An open note that closes leaves the column through
    /// `closeOpenNote`, and its model stays here to offer the undo in the sidebar unless the offer
    /// was dismissed while the delete ran. A capture surface that showed the note offers the undo
    /// itself.
    func delete(
        _ id: NoteID, detail: NoteViewModel, commitEdits: () async -> Bool = { true },
        closeOpenNote: () -> Void = {}, makeModel: () -> NoteViewModel
    ) async {
        dismiss()
        let generation = dismissGeneration
        guard detail.mode == .note(id) || detail.noteID == id else {
            await deleteElsewhere(id, generation: generation, makeModel: makeModel)
            return
        }
        guard detail.recording == .idle, !detail.isEnding, detail.editConflicts.isEmpty else { return }
        // Keep an unresolved editor/save failure visible instead of clearing it before deletion.
        // Only clear a problem recorded by an earlier failed delete of this same note so retry works.
        if let existing = detail.problem {
            guard let previous = lastFailedDelete, previous.note == id, previous.problem == existing else {
                return
            }
            detail.dismissProblem()
        }
        lastFailedDelete = nil
        deletingNote = id
        defer { if deletingNote == id { deletingNote = nil } }
        guard await commitEdits() else { return }
        detail.endCapture()
        await detail.settle()
        guard detail.recording == .idle, detail.captureFinished, detail.editConflicts.isEmpty,
            detail.problem == nil
        else { return }
        guard detail.mode == .note(id) || detail.noteID == id else {
            await deleteElsewhere(id, generation: generation, makeModel: makeModel)
            return
        }
        detail.deleteNote()
        await detail.settle()
        if detail.mode == .note(id) {
            if detail.isClosed {
                guard detail.captureFinished else { return }
                if dismissGeneration == generation {
                    model = detail
                } else {
                    detail.dismissUndo()
                }
                closeOpenNote()
            } else if let problem = detail.problem {
                lastFailedDelete = (id, problem)
            }
        } else {
            if let problem = detail.problem {
                lastFailedDelete = (id, problem)
            }
            if dismissGeneration != generation {
                detail.dismissUndo()
            }
        }
    }

    private func deleteElsewhere(_ id: NoteID, generation: UInt64, makeModel: () -> NoteViewModel) async {
        let target = makeModel()
        model = target
        target.deleteNote()
        await target.settle()
        if dismissGeneration != generation {
            target.dismissUndo()
            if model === target { model = nil }
        }
    }

    func dismiss() {
        dismissGeneration &+= 1
        model?.dismissUndo()
        model = nil
    }

    /// Clears a sidebar Undo offer when the person starts typing or recording on the detail
    /// surface, so the offer lasts until the next action even when the detail owns a different
    /// model than the deleted note.
    func dismissForDetailActivity(fieldText: String, typedCapture: CaptureID?, recording: KnotUI.RecordingPhase) {
        guard model != nil else { return }
        if !fieldText.isEmpty || typedCapture != nil || recording != .idle {
            dismiss()
        }
    }

    /// Clears the sidebar Undo offer if the note was restored or purged outside this model.
    func reconcile(using notes: any NoteStore) async {
        guard let current = model, case .deletedNote(let id) = current.undoOffer else { return }
        do {
            let read = try await notes.note(id)
            guard model === current, case .deletedNote(id) = current.undoOffer else { return }
            if read?.note.deletedAt == nil { dismiss() }
        } catch {}
    }

    /// Watches store changes while a sidebar Undo offer is visible and dismisses it if restored.
    func observeUndo(using notes: any NoteStore) async {
        guard model?.undoOffer != nil else { return }
        let signals = notes.changeSignals()
        await reconcile(using: notes)
        for await _ in signals {
            guard !Task.isCancelled, model?.undoOffer != nil else { return }
            await reconcile(using: notes)
        }
    }
}

extension NoteViewModel {
    /// The field's typed capture is saved and ended, with nothing left in the field.
    var captureFinished: Bool {
        if case .couldNotSave = problem { return false }
        return typedCapture == nil && fieldText.isEmpty
    }
}

/// Keeps a single `RecentlyDeletedViewModel.observeStore()` subscription active across Settings
/// and any open Recently Deleted sheet.
enum MacRecentlyDeletedObservation {
    static func observesInSettings(
        settingsOpen: Bool, settingsSheetOpen: Bool, mainWindowSheetOpen: Bool
    ) -> Bool {
        settingsOpen && !settingsSheetOpen && !mainWindowSheetOpen
    }
}
