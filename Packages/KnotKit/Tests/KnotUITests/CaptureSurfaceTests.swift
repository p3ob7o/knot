import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotUI

/// The capture surface: the note it shows follows the window until the first keystroke, and the
/// store decides where a capture lands (docs/product-spec.md §4.1, docs/plan/WP-21.md).
@MainActor
@Suite struct CaptureSurfaceTests {
    #if !os(watchOS)
        @Test(arguments: [CaptureSurface.app, .macWindow, .macPanel])
        func macDoneAppearsOnlyForTypingOutsideThePanel(surface: CaptureSurface) {
            let capture: CaptureID = StoreRig().ids.make()
            let showsDone = surface != .macPanel
            #expect(!NoteView.showsMacDone(surface: surface, typedCapture: nil, fieldText: ""))
            #expect(NoteView.showsMacDone(surface: surface, typedCapture: capture, fieldText: "") == showsDone)
            #expect(NoteView.showsMacDone(surface: surface, typedCapture: nil, fieldText: "Test draft") == showsDone)
            #expect(
                NoteView.showsMacDone(surface: surface, typedCapture: capture, fieldText: "Test draft") == showsDone)
        }
    #endif

    @Test func reopeningCaptureFollowsTheAppendWindowAgain() async throws {
        let rig = StoreRig()
        let earlier = try await rig.typed("Earlier thought", at: rig.clock.now().addingTimeInterval(-10))
        let model = rig.capture()
        await model.refresh()
        #expect(model.noteID == earlier.noteID)

        model.newNote()
        await model.settle()
        #expect(model.isNewNote)
        #expect(model.noteID == nil)

        model.followWindowOnPresentation()
        await model.settle()
        #expect(!model.isNewNote)
        #expect(model.noteID == earlier.noteID)
    }

    @Test("capture-window-runs-out-while-field-empty", .tags(.named))
    func windowRunsOutWhileFieldEmpty() async throws {
        let rig = StoreRig(window: try AppendWindow(minutes: 5))
        let start = rig.clock.now()
        let earlier = try await rig.typed("buy stamps", at: start)
        rig.clock.advance(by: 60)

        let model = rig.capture()
        await model.refresh()
        // Inside the window the surface shows the note a capture would join, with its segments.
        #expect(model.noteID == earlier.noteID)
        #expect(model.items.map(\.text) == ["buy stamps"])

        // The window runs out while the field is still empty: the earlier note leaves.
        rig.clock.advance(by: 5 * 60)
        await model.refresh()
        #expect(model.noteID == nil)
        #expect(model.items.isEmpty)
        #expect(model.fieldText.isEmpty)
    }

    @Test func surfaceStaysOnTheNoteJustInsideTheWindow() async throws {
        let rig = StoreRig(window: try AppendWindow(minutes: 5))
        let earlier = try await rig.typed("roof", at: rig.clock.now())
        // The capture ended ten seconds after it started: just under five minutes after its end.
        rig.clock.advance(by: 10 + 5 * 60 - 1)
        let model = rig.capture()
        await model.refresh()
        #expect(model.noteID == earlier.noteID)
    }

    @Test func destinationIsFixedAtTheFirstKeystroke() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let earlier = try #require(try await rig.type("first line"))
        let model = rig.capture()
        await model.refresh()
        #expect(model.noteID == earlier)

        model.fieldChanged("s")
        model.fieldChanged("second")
        await settled(model)
        #expect(model.typedCapture != nil)
        #expect(model.noteID == earlier)
        // The field shows the open capture: the segments above it are the earlier ones only.
        #expect(model.items.map(\.text) == ["first line"])

        // Asking the store again does not move a capture that has begun.
        await model.refresh()
        #expect(model.noteID == earlier)

        model.endCapture()
        await settled(model)
        #expect(model.typedCapture == nil)
        #expect(model.fieldText.isEmpty)
        let stored = try #require(try await rig.environment.notes.note(earlier))
        #expect(stored.liveSegments.map(\.text) == ["first line", "second"])
    }

    @Test func anEmptyCaptureLeavesNothing() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture()
        await model.refresh()
        model.fieldChanged("  ")
        model.fieldChanged("")
        model.endCapture()
        await settled(model)
        let page = try await rig.environment.notes.stream(after: nil, limit: 10)
        #expect(page.notes.isEmpty)
        #expect(model.typedCapture == nil)
    }

    @Test func newNoteForcesANewNoteInsideTheWindow() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let earlier = try #require(try await rig.type("about the roof"))
        let model = rig.capture()
        await model.refresh()
        #expect(model.offersNewNote)

        model.newNote()
        await settled(model)
        #expect(model.isNewNote)
        #expect(model.noteID == nil)

        model.fieldChanged("buy stamps")
        model.endCapture()
        await settled(model)
        let landed = try #require(model.noteID)
        #expect(landed != earlier)
        let stamps = try #require(try await rig.environment.notes.note(landed))
        #expect(stamps.liveSegments.map(\.text) == ["buy stamps"])
    }

    @Test func newNoteEndsTheTypedCaptureWhereItStands() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture()
        await model.refresh()
        model.fieldChanged("kept as it stands")
        await settled(model)
        let first = try #require(model.noteID)

        model.newNote()
        await settled(model)
        #expect(model.typedCapture == nil)
        #expect(model.noteID == nil)
        let stored = try #require(try await rig.environment.notes.note(first))
        #expect(stored.liveSegments.map(\.text) == ["kept as it stands"])
    }

    @Test func anOpenNoteAppendsToItself() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let older = try #require(try await rig.type("an older note"))
        let newer = try #require(try await rig.type("a newer note", placement: .newNote))
        #expect(older != newer)

        // Capturing from inside an open note appends to it, whatever the window says (rule 5).
        let model = rig.open(older)
        await model.refresh()
        #expect(model.offersNewNote)
        model.fieldChanged("added inside")
        model.endCapture()
        await settled(model)
        let stored = try #require(try await rig.environment.notes.note(older))
        #expect(stored.liveSegments.map(\.text) == ["an older note", "added inside"])
        #expect(model.noteID == older)
    }
}

/// The apps' own capture surfaces, which do not follow the append window: a new note is a new
/// note, and the surface adds only to the note it shows (docs/product-spec.md §3, rule 4). The
/// rig's window stays open for a day, so nothing here starts a new note because time passed.
@MainActor
@Suite struct NewNoteSurfaceTests {
    @Test func aFreshSurfaceStaysBlankInsideTheWindow() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        _ = try #require(try await rig.type("ended a moment ago"))
        let model = rig.capture(followsAppendWindow: false)
        await model.refresh()
        #expect(model.noteID == nil)
        #expect(model.items.isEmpty)
        #expect(!model.offersNewNote)

        // With no window to follow, the surface polls nothing: the call returns at once.
        await model.followWindow(every: .seconds(3600))
        model.followWindowOnPresentation()
        await settled(model)
        await model.refresh()
        #expect(model.noteID == nil)
    }

    @Test func typingOnAFreshSurfaceStartsANewNote() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let earlier = try #require(try await rig.type("about the roof"))
        let model = rig.capture(followsAppendWindow: false)
        await model.refresh()
        model.fieldChanged("buy stamps")
        model.endCapture()
        await settled(model)
        let landed = try #require(model.noteID)
        #expect(landed != earlier)
        #expect(try await texts(of: earlier, in: rig) == ["about the roof"])
        #expect(try await texts(of: landed, in: rig) == ["buy stamps"])
    }

    @Test func recordingOnAFreshSurfaceStartsANewNote() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let earlier = try #require(try await rig.type("about the roof"))
        let model = rig.capture(followsAppendWindow: false)
        await model.refresh()
        let landed = try await record(on: model)
        #expect(landed != earlier)
        #expect(try await texts(of: earlier, in: rig) == ["about the roof"])
    }

    @Test func anOpenSurfaceAddsToItsNoteUntilItIsPreparedAgain() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture(followsAppendWindow: false)
        await model.refresh()
        model.fieldChanged("first")
        model.endCapture()
        await settled(model)
        let first = try #require(model.noteID)

        // A capture made elsewhere meanwhile does not take the surface's place.
        let elsewhere = try #require(try await rig.type("elsewhere", placement: .newNote))
        await model.refresh()
        #expect(model.noteID == first)
        model.fieldChanged("second")
        model.endCapture()
        await settled(model)
        #expect(try await texts(of: first, in: rig) == ["first", "second"])
        #expect(try await texts(of: elsewhere, in: rig) == ["elsewhere"])

        model.prepareNewCapture()
        await settled(model)
        await model.refresh()
        #expect(model.noteID == nil)
        model.fieldChanged("third")
        model.endCapture()
        await settled(model)
        #expect(model.noteID != first)
        #expect(try await texts(of: first, in: rig) == ["first", "second"])
    }

    /// New note on Notes: typing may begin right after preparing without yielding, and must
    /// start a new note rather than joining the previous one.
    @Test func typingRightAfterPreparingStartsANewNote() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture(followsAppendWindow: false)
        model.fieldChanged("the first note")
        model.endCapture()
        await settled(model)
        let first = try #require(model.noteID)

        model.prepareNewCapture()
        model.fieldChanged("the second note")
        model.endCapture()
        await settled(model)
        let second = try #require(model.noteID)
        #expect(second != first)
        #expect(try await texts(of: first, in: rig) == ["the first note"])
        #expect(try await texts(of: second, in: rig) == ["the second note"])
    }

    /// Record on Notes: the press follows the reset at once, and must not outrun it.
    @Test func aPressRightAfterPreparingRecordsIntoANewNote() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture(followsAppendWindow: false)
        model.fieldChanged("the note on the surface")
        model.endCapture()
        await settled(model)
        let shown = try #require(model.noteID)

        model.prepareNewCapture()
        #expect(try await record(on: model) != shown)
        #expect(try await texts(of: shown, in: rig) == ["the note on the surface"])
    }

    @Test func preparingLeavesTypedTextAndARunningRecordingAlone() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture(followsAppendWindow: false)
        model.fieldChanged("still typing")
        await settled(model)
        let note = try #require(model.noteID)
        model.prepareNewCapture()
        await settled(model)
        #expect(model.fieldText == "still typing")
        #expect(model.noteID == note)

        // Rule 13: a recording started while typing is the next segment of the same note.
        model.press(.holdStart)
        await settled(model)
        #expect(model.recording.isRecording)
        model.prepareNewCapture()
        await settled(model)
        #expect(model.noteID == note)
        model.press(.holdRelease)
        await settled(model)
        #expect(model.noteID == note)
        #expect(try await rig.environment.notes.note(note)?.liveSegments.map(\.kind) == [.typed, .voice])
    }

    @Test func aDeletedNoteLeavesTheSurface() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let model = rig.capture(followsAppendWindow: false)
        model.fieldChanged("soon deleted")
        model.endCapture()
        await settled(model)
        let deleted = try #require(model.noteID)
        model.deleteNote()
        await settled(model)
        #expect(model.noteID == nil)
        #expect(model.undoOffer == .deletedNote(deleted))

        model.fieldChanged("after the delete")
        model.endCapture()
        await settled(model)
        #expect(model.problem == nil)
        let next = try #require(model.noteID)
        #expect(next != deleted)
        #expect(try await texts(of: next, in: rig) == ["after the delete"])
    }

    @Test func anOpenedNoteStillTakesItsCaptures() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let older = try #require(try await rig.type("an older note"))
        _ = try #require(try await rig.type("a newer note", placement: .newNote))
        let model = NoteViewModel(
            environment: rig.environment, context: rig.context, opening: older, followsAppendWindow: false,
            announcer: rig.announcer)
        await model.refresh()
        model.fieldChanged("added inside")
        model.endCapture()
        await settled(model)
        #expect(model.noteID == older)
        #expect(try await texts(of: older, in: rig) == ["an older note", "added inside"])
    }

    /// An Action Button recording follows the window. The surface shows the note it joined.
    @Test func aRecordingFromElsewhereShowsTheNoteItJoined() async throws {
        let rig = await PreviewRig.make()
        defer { rig.remove() }
        let earlier = try #require(try await rig.type("about the roof"))
        let engine = ObservedCaptureEngine(rig.environment.engine)
        var environment = rig.environment
        environment.engine = engine
        let model = NoteViewModel(
            environment: environment, context: rig.context, followsAppendWindow: false, announcer: rig.announcer)
        model.prepareNewCapture()
        await settled(model)
        let observing = Task { await model.observeRecordings() }
        defer { observing.cancel() }
        #expect(await eventually("the surface to observe recordings") { engine.isObserving })

        let request = CaptureRequest(kind: .voice, surface: .intent, placement: .window)
        let start = rig.environment.clock.now()
        _ = try await rig.environment.engine.press(Press(.holdStart, at: start), recording: request)
        #expect(await eventually("the surface to show the recording's note") { model.noteID == earlier })
        #expect(model.recording.isRecording)
        await model.refresh()
        #expect(model.noteID == earlier)

        _ = try await rig.environment.engine.press(Press(.holdRelease, at: start), recording: request)
        #expect(await eventually("the recording to end") { model.recording == .idle })
        await settled(model)
        await model.refresh()
        #expect(model.noteID == earlier)
        #expect(try await rig.environment.notes.note(earlier)?.liveSegments.map(\.kind) == [.typed, .voice])
    }

    /// Records with a hold, which no press timing can discard, and returns the note it made.
    private func record(on model: NoteViewModel) async throws -> NoteID {
        model.press(.holdStart)
        await settled(model)
        #expect(model.recording.isRecording)
        model.press(.holdRelease)
        await settled(model)
        #expect(model.recording == .idle)
        return try #require(model.noteID)
    }

    private func texts(of note: NoteID, in rig: PreviewRig) async throws -> [String]? {
        try await rig.environment.notes.note(note)?.liveSegments.map(\.text)
    }
}

@MainActor
@Test func aRefusedSaveRequiresAnAnsweredUpdateEvenAfterRevertingTheField() async throws {
    let rig = await PreviewRig.make()
    defer { rig.remove() }
    let flaky = FlakyEngine(rig.environment.engine)
    var environment = rig.environment
    environment.engine = flaky
    let model = NoteViewModel(environment: environment, context: rig.context, announcer: rig.announcer)
    model.fieldChanged("first")
    await settled(model)
    let id = try #require(model.typedCapture)

    flaky.failUpdates(true)
    model.fieldChanged("first and more")
    await settled(model)
    model.fieldChanged("first")
    model.endCapture()
    await settled(model)
    #expect(model.typedCapture == id)
    #expect(model.fieldText == "first")
    #expect(try await environment.notes.capture(id)?.outcome == .open)

    flaky.failUpdates(false)
    model.endCapture()
    await settled(model)
    #expect(model.typedCapture == nil)
    #expect(model.fieldText.isEmpty)
    #expect(try await environment.notes.segment(SegmentID(id))?.text == "first")
}

@MainActor
@Test(arguments: [("first and more", " and more"), ("rewritten entirely", "rewritten entirely")])
func aCaptureEndedByAnotherSurfaceLeavesOnlyUnsavedTextInTheField(draft: String, remainder: String) async throws {
    let rig = await PreviewRig.make()
    defer { rig.remove() }
    let engine = rig.environment.engine
    let flaky = FlakyEngine(engine)
    var environment = rig.environment
    environment.engine = flaky
    let model = NoteViewModel(environment: environment, context: rig.context, announcer: rig.announcer)
    model.fieldChanged("first")
    await settled(model)
    let id = try #require(model.typedCapture)

    flaky.failUpdates(true)
    model.fieldChanged(draft)
    await settled(model)
    let other = try await engine.begin(CaptureRequest(kind: .typed, surface: .macWindow, text: "on the other surface"))
    _ = try await engine.end(other.captureID)
    #expect(await eventually("the earlier field to receive its terminal state") { model.typedCapture == nil })
    #expect(model.fieldText == remainder)
    #expect(try await environment.notes.segment(SegmentID(id))?.text == "first")

    flaky.failUpdates(false)
    model.fieldChanged(remainder + ".")
    await settled(model)
    let next = try #require(model.typedCapture)
    #expect(next != id)
    model.endCapture()
    await settled(model)
    #expect(try await environment.notes.segment(SegmentID(next))?.text == remainder + ".")
}

@MainActor
@Test func unchangedFieldCallbacksStillRetryUnsavedDraftAndRemainder() async throws {
    let rig = await PreviewRig.make()
    defer { rig.remove() }
    let engine = rig.environment.engine
    let flaky = FlakyEngine(engine)
    var environment = rig.environment
    environment.engine = flaky
    let timer = ManualRecordingClock()

    // Seed two segments so an active Undo offer can coexist with a refused field update.
    let first = try await engine.begin(CaptureRequest(kind: .typed, surface: .app, text: "seed one"))
    _ = try await engine.end(first.captureID)
    let noteID = try #require(first.noteID)
    let second = try await engine.begin(
        CaptureRequest(kind: .typed, surface: .app, placement: .named(noteID), text: "seed two"))
    _ = try await engine.end(second.captureID)
    let secondSegment = SegmentID(second.captureID)

    let model = NoteViewModel(
        environment: environment, context: rig.context, opening: noteID, announcer: rig.announcer,
        recordingClock: timer.clock)
    await model.refresh()

    // Case 1: refused update leaves draft.needsSave == true. Equal-value callback retries once
    // storage recovers without dismissing an active Undo offer.
    model.fieldChanged("draft")
    await settled(model)
    let id = try #require(model.typedCapture)

    flaky.failUpdates(true)
    model.fieldChanged("draft more")
    await settled(model)
    #expect(model.problem != nil)

    model.delete(secondSegment)
    await settled(model)
    #expect(model.undoOffer == .deletedSegment(secondSegment))

    flaky.failUpdates(false)
    model.fieldChanged("draft more")
    await settled(model)
    #expect(model.problem == nil)
    #expect(model.undoOffer == .deletedSegment(secondSegment))
    #expect(try await environment.notes.segment(SegmentID(id))?.text == "draft more")

    // Case 2: two equal callbacks delivered before the first update reports a transient failure
    // still retry through the queued second saveField().
    flaky.failNextUpdates(1)
    model.fieldChanged("draft twice")
    model.fieldChanged("draft twice")
    await settled(model)
    #expect(model.problem == nil)
    #expect(try await environment.notes.segment(SegmentID(id))?.text == "draft twice")

    // Case 3: another surface ends the capture leaving a nonempty remainder with draft == nil.
    // Equal-value callback retries the remainder directly without needing another character.
    flaky.failUpdates(true)
    model.fieldChanged("draft twice tail")
    await settled(model)
    let other = try await engine.begin(CaptureRequest(kind: .typed, surface: .macWindow, text: "other"))
    _ = try await engine.end(other.captureID)
    #expect(await eventually("the earlier field to receive its terminal state") { model.typedCapture == nil })
    #expect(model.fieldText == " tail")

    flaky.failUpdates(false)
    let firstSegment = SegmentID(first.captureID)
    model.delete(firstSegment)
    await settled(model)
    #expect(model.undoOffer == .deletedSegment(firstSegment))

    model.fieldChanged(" tail")
    await settled(model)
    let remainderID = try #require(model.typedCapture)
    #expect(remainderID != id)
    #expect(model.undoOffer == .deletedSegment(firstSegment))
    #expect(try await environment.notes.segment(SegmentID(remainderID))?.text == " tail")
}
