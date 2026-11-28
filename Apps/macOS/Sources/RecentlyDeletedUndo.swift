import KnotCore
import KnotUI

extension NoteViewModel {
    /// The store may have restored an item while its local undo offer is still showing.
    func dismissRestoredDeletionUndo(in notes: any NoteStore) async {
        await settle()
        guard let offer = undoOffer else { return }
        switch offer {
        case .deletedNote(let id):
            guard let record = try? await notes.note(id), record.note.deletedAt == nil else { return }
        case .deletedSegment(let id):
            guard let record = try? await notes.segment(id), record.deletedAt == nil else { return }
        case .moved:
            return
        }
        if undoOffer == offer { dismissUndo() }
    }
}
