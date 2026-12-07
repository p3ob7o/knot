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

    func delete(_ id: NoteID, detail: NoteViewModel, makeModel: () -> NoteViewModel) async {
        dismiss()
        let target: NoteViewModel
        if detail.mode == .note(id) || detail.noteID == id {
            target = detail
        } else {
            target = makeModel()
            model = target
        }
        target.deleteNote()
        await target.settle()
    }

    func dismiss() {
        model?.dismissUndo()
        model = nil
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

/// Keeps a single `RecentlyDeletedViewModel.observeStore()` subscription active across Settings
/// and any open Recently Deleted sheet.
enum MacRecentlyDeletedObservation {
    static func observesInSettings(
        settingsOpen: Bool, settingsSheetOpen: Bool, mainWindowSheetOpen: Bool
    ) -> Bool {
        settingsOpen && !settingsSheetOpen && !mainWindowSheetOpen
    }
}
