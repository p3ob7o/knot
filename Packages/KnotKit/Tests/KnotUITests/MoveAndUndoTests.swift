import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import KnotUI
import Testing

/// "Move to its own note" and the undos of the note's view model (docs/product-spec.md §7,
/// assumption A37).
@MainActor
@Suite struct MoveAndUndoTests {
    /// A note of two typed captures, ten seconds apart.
    func twoCaptures(_ rig: StoreRig) async throws -> (note: NoteID, first: SegmentID, second: SegmentID) {
        let first = try await rig.typed("about the roof", at: rig.clock.now())
        rig.clock.advance(by: 30)
        let second = try await rig.typed("buy stamps", at: rig.clock.now())
        #expect(first.noteID == second.noteID)
        return (first.noteID, try #require(first.segmentIDs.first), try #require(second.segmentIDs.first))
    }

    @Test func undoExpiresAfterSixSecondsOrOnTheNextEdit() async throws {
        let rig = StoreRig()
        let (note, first, second) = try await twoCaptures(rig)
        let timer = ManualRecordingClock()
        let model = NoteViewModel(
            environment: rig.environment, context: rig.context(), opening: note, announcer: rig.announcer,
            recordingClock: timer.clock)
        await model.refresh()

        model.delete(second)
        await model.settle()
        #expect(model.undoOffer == .deletedSegment(second))
        #expect(await eventually("Undo to schedule its expiry") { timer.deadline != nil })
        #expect(timer.deadline == .seconds(6))
        timer.advance(by: .seconds(5))
        #expect(model.undoOffer == .deletedSegment(second))
        timer.advance(by: .seconds(1))
        #expect(await eventually("Undo to expire") { model.undoOffer == nil })
        #expect(model.undoOffer == nil)

        _ = try await rig.notes.restore(.segment(second))
        await model.refresh()
        model.delete(second)
        await model.settle()
        #expect(model.undoOffer == .deletedSegment(second))
        model.beginEditing(first)
        #expect(model.undoOffer == nil)
    }

    @Test func unchangedFieldCallbacksPreserveInFlightAndActiveUndoOffers() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let firstCapture = try await rig.environment.engine.begin(
            CaptureRequest(kind: .typed, surface: .app, text: "about the roof"))
        _ = try await rig.environment.engine.end(firstCapture.captureID)
        let note = try #require(firstCapture.noteID)
        let secondCapture = try await rig.environment.engine.begin(
            CaptureRequest(kind: .typed, surface: .app, placement: .named(note), text: "buy stamps"))
        _ = try await rig.environment.engine.end(secondCapture.captureID)
        #expect(secondCapture.noteID == note)
        let first = SegmentID(firstCapture.captureID)
        let second = SegmentID(secondCapture.captureID)

        let timer = ManualRecordingClock()
        let model = NoteViewModel(
            environment: rig.environment, context: rig.context, opening: note, announcer: rig.announcer,
            recordingClock: timer.clock)

        // Move before refresh() populates record, and deliver a no-op empty field callback
        // while the queued move is still in flight (as macOS TextField bindings can do on focus).
        model.moveToOwnNote(second)
        model.fieldChanged("")
        await settled(model)
        guard case .moved(let moved, _) = model.undoOffer else {
            Issue.record("No-op empty fieldChanged dropped the in-flight move undo offer.")
            return
        }
        #expect(moved == second)

        // An unchanged callback after the offer appears must keep it alive too.
        model.fieldChanged("")
        #expect(model.undoOffer != nil)

        // Real typing still dismisses the undo offer immediately.
        model.fieldChanged("next thought")
        #expect(model.undoOffer == nil)
        await settled(model)

        // Unchanged non-empty callbacks likewise leave a later undo offer intact.
        model.delete(first)
        model.fieldChanged("next thought")
        await settled(model)
        #expect(model.undoOffer == .deletedSegment(first))
        model.fieldChanged("next thought")
        #expect(model.undoOffer == .deletedSegment(first))

        model.fieldChanged("next thought!")
        #expect(model.undoOffer == nil)
        await settled(model)
    }

    @Test("move-action-when-offered", .tags(.named))
    func moveOfferedWhenTheNoteHoldsAnotherCapture() async throws {
        // A note with one capture: the move is not offered, Delete is.
        let alone = StoreRig()
        let only = try await alone.typed("alone", at: alone.clock.now())
        let lonely = alone.open(only.noteID)
        await lonely.refresh()
        #expect(lonely.items.count == 1)
        #expect(!lonely.items[0].actions.contains(.moveToOwnNote))
        #expect(lonely.items[0].actions.contains(.delete))

        // A note with two captures: each offers the move, beside Delete.
        let rig = StoreRig()
        let (note, first, second) = try await twoCaptures(rig)
        let model = rig.open(note)
        await model.refresh()
        for item in model.items {
            #expect(item.actions.suffix(2) == [.moveToOwnNote, .delete])
        }

        // A conflict copy never offers it, and does not count as another capture.
        let clock = FakeClock()
        let ids = SeededIDGenerator(seed: 9, clock: clock)
        let device: DeviceID = ids.make()
        let noteID: NoteID = ids.make()
        let original = try Build.typed(ids.make(), in: noteID, from: clock.now(), text: "mine", origin: .device(device))
        let copy = try Build.conflictCopy(of: original, losingDevice: ids.make(), text: "theirs")
        let record = NoteRecord(
            note: Build.note(noteID, at: clock.now()), segments: [original, copy], storeID: ids.make(), generation: 0)
        let items = SegmentPresenter.items(for: record, assets: [:], thisDevice: device, speech: .ready)
        #expect(items.count == 2)
        #expect(items.allSatisfy { !$0.actions.contains(.moveToOwnNote) })
        #expect(items[1].isConflictCopy)

        // A capture still in progress offers nothing.
        var draft = try Build.typed(
            ids.make(), in: noteID, from: clock.now().addingTimeInterval(30), text: "typing", origin: .device(device))
        draft.state = .typed(.draft)
        let withDraft = NoteRecord(
            note: Build.note(noteID, at: clock.now()), segments: [original, draft], storeID: ids.make(), generation: 0)
        let drafted = SegmentPresenter.items(for: withDraft, assets: [:], thisDevice: device, speech: .ready)
        #expect(drafted[1].actions.isEmpty)
        #expect(drafted[0].actions.contains(.moveToOwnNote))

        // Moved out, the segment is in a note of its own, and the note it left stays in front
        // of the person with the move undoable at once.
        model.moveToOwnNote(second)
        await settled(model)
        guard case .moved(let moved, let newNote) = model.undoOffer else {
            Issue.record("No undo offered for the move.")
            return
        }
        #expect(moved == second)
        #expect(newNote != note)
        #expect(model.noteID == note)
        #expect(model.items.map(\.id) == [first])
        // The note now holds one capture: the move is no longer offered there.
        #expect(!model.items[0].actions.contains(.moveToOwnNote))
        #expect(try await rig.notes.segment(second)?.noteID == newNote)

        // The undo is the store's return.
        model.undo()
        await settled(model)
        #expect(model.undoOffer == nil)
        #expect(model.problem == nil)
        #expect(model.items.map(\.id) == [first, second])
        #expect(try await rig.notes.segment(second)?.noteID == note)
    }

    @Test("move-undo-after-note-it-left-deleted", .tags(.named))
    func undoAfterTheNoteItLeftWasDeleted() async throws {
        let rig = StoreRig()
        let (note, _, second) = try await twoCaptures(rig)
        let model = rig.open(note)
        await model.refresh()
        model.moveToOwnNote(second)
        await settled(model)
        guard case .moved(_, let newNote) = model.undoOffer else {
            Issue.record("No undo offered for the move.")
            return
        }

        // The note it left is deleted, on another device, before the undo.
        _ = try await rig.notes.delete(.note(note))
        let before = try await rig.notes.cursor()

        model.undo()
        await settled(model)
        // The return is refused and changes nothing: the segment stays in its new note.
        guard case .undoRefused = model.problem else {
            Issue.record("The undo was not refused: \(String(describing: model.problem))")
            return
        }
        #expect(model.undoOffer == nil)
        #expect(try await rig.notes.segment(second)?.noteID == newNote)
        #expect(try await rig.notes.cursor() == before)
        #expect(try await rig.notes.note(newNote)?.liveSegments.map(\.id) == [second])
        // The open note says it was deleted elsewhere, and offers to restore it.
        #expect(model.isDeletedElsewhere)
    }

    @Test func deleteIsUndoneAtOnce() async throws {
        let rig = StoreRig()
        let (note, first, second) = try await twoCaptures(rig)
        let model = rig.open(note)
        await model.refresh()
        model.delete(first)
        await settled(model)
        #expect(model.undoOffer == .deletedSegment(first))
        #expect(model.items.map(\.id) == [second])
        model.undo()
        await settled(model)
        #expect(model.items.map(\.id) == [first, second])
    }

    @Test func aNoteDeletedElsewhereSaysSoAndOffersToRestoreIt() async throws {
        let rig = StoreRig()
        let (note, _, _) = try await twoCaptures(rig)
        let model = rig.open(note)
        await model.refresh()
        #expect(!model.isDeletedElsewhere)

        _ = try await rig.notes.delete(.note(note))
        await model.refresh()
        #expect(model.isDeletedElsewhere)

        model.restoreDeletedNote()
        await settled(model)
        #expect(!model.isDeletedElsewhere)
        #expect(try await rig.notes.note(note)?.note.deletedAt == nil)
    }

    @Test func deletingTheOpenNoteHereClosesItWithoutSayingElsewhere() async throws {
        let rig = StoreRig()
        let (note, _, _) = try await twoCaptures(rig)
        let model = rig.open(note)
        await model.refresh()
        model.deleteNote()
        await settled(model)
        #expect(model.isClosed)
        #expect(!model.isDeletedElsewhere)
        #expect(model.undoOffer == .deletedNote(note))
        model.undo()
        await settled(model)
        #expect(!model.isClosed)
    }

    @Test func openingANoteClearsItsArrivalMarks() async throws {
        let clock = FakeClock()
        let ids = SeededIDGenerator(seed: 11, clock: clock)
        let device: DeviceID = ids.make()
        let noteID: NoteID = ids.make()
        var late = try Build.typed(ids.make(), in: noteID, from: clock.now(), text: "late", origin: .device(device))
        late.arrivedAt = clock.now()
        let record = NoteRecord(
            note: Build.note(noteID, at: clock.now()), segments: [late], storeID: ids.make(), generation: 0)
        let rig = StoreRig(seed: [record])
        let stream = StreamViewModel(environment: rig.environment, context: rig.context(thisDevice: device))
        await stream.load()
        #expect(stream.rows.first?.hasArrived == true)

        let model = rig.open(noteID, thisDevice: device)
        await model.refresh()
        #expect(model.items.first?.hasArrived == false)
        #expect(try await rig.notes.segment(late.id)?.arrivedAt == nil)
        await stream.load()
        #expect(stream.rows.first?.hasArrived == false)
    }

    @Test func editsReplaceTheTextAsThePersons() async throws {
        let rig = StoreRig()
        let (note, first, _) = try await twoCaptures(rig)
        let model = rig.open(note)
        await model.refresh()
        model.editText(of: first, to: "about the roof, again")
        await settled(model)
        let read = try #require(try await rig.notes.segment(first))
        #expect(read.text == "about the roof, again")
        #expect(read.textOrigin == .edited)
        #expect(model.noteText == "about the roof, again\n\nbuy stamps")
    }
}
