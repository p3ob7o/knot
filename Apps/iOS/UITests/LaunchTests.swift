import UIKit
import XCTest

/// The skeleton's UI smoke tests, on the iPhone and the iPad simulators. Every launch goes
/// through `KnotLauncher`, so the app carries the agent's mark. Synthetic text only.
final class KnotIOSLaunchTests: XCTestCase {
    /// The longest any wait of these tests lasts before it fails.
    let limit: TimeInterval = 600

    override func setUp() {
        continueAfterFailure = false
    }

    /// On `.preview`: Knot launches straight into capture with the field focused, a typed line
    /// is saved, and the stream shows it. New note then opens a blank page, whose line is a
    /// second note, and opening the first note adds to it.
    @MainActor
    func testLaunchIntoCaptureTypeAndFindTheLineInTheStream() throws {
        let line = "A synthetic line for the stream"
        let app = KnotLauncher.launch(.preview)

        let field = captureField(in: app)
        assertCaptureIsReady(in: app)
        let firstScreen = XCTAttachment(screenshot: app.screenshot())
        firstScreen.name = "Launch capture"
        firstScreen.lifetime = .keepAlways
        add(firstScreen)

        // No tap: the field has the keyboard's focus when the surface appears
        // (docs/product-spec.md §4.1), so the keystrokes reach it as they are.
        app.typeText(line)
        XCTAssertEqual(field.value as? String, line)
        try app.auditAccessibility()

        // The stream is one step away. Leaving the surface ends the capture, and the stream
        // shows the line.
        try assertStreamShows(line, in: app)
        XCTAssertTrue(app.navigationBars["Notes"].exists)

        // New note opens a blank page inside the append window too, and typing goes straight
        // into its field.
        let second = "One more thought"
        app.buttons["shell.compose"].tap()
        assertCaptureIsReady(in: app)
        XCTAssertFalse(segment(line, in: app).exists, "The earlier note is not on the capture page.")
        app.typeText(second)
        XCTAssertEqual(field.value as? String, second)
        XCTAssertFalse(segment(line, in: app).exists)
        try assertStreamShows(second, in: app)
        let firstRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", line)).firstMatch
        XCTAssertTrue(firstRow.exists, "The first note keeps a row of its own.")
        XCTAssertFalse(firstRow.label.contains(second))

        // Opening the first note adds to it.
        let added = "Added to the first note"
        firstRow.tap()
        XCTAssertTrue(segment(line, in: app).waitForExistence(timeout: limit))
        let keyboard = app.keyboards.firstMatch
        tapCaptureControl(field, named: "Capture field", in: app, keyboardVisible: false, expecting: "the keyboard") {
            keyboard.exists
        }
        app.typeText(added)
        XCTAssertEqual(field.value as? String, added)
        XCTAssertTrue(segment(line, in: app).exists)
        XCTAssertFalse(segment(second, in: app).exists)
        app.navigationBars.buttons["Notes"].tap()
        // A row previews its note's latest segment.
        let grown = NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", line, added)
        XCTAssertTrue(app.buttons.containing(grown).firstMatch.waitForExistence(timeout: limit))
    }

    /// One tap on Record, beside New note on Notes, starts a recording in a new note.
    @MainActor
    func testRecordsFromNotesWithOneTapIntoANewNote() throws {
        let line = "A synthetic line before the recording"
        let app = KnotLauncher.launch(.preview)
        assertCaptureIsReady(in: app)
        app.typeText(line)
        try assertStreamShows(line, in: app)

        let compose = app.buttons["shell.compose"]
        let record = app.buttons["shell.record"]
        keepScreenshot("Notes with Record", of: app)
        XCTAssertEqual(compose.label, "New note")
        XCTAssertEqual(record.label, "Record")
        for control in [compose, record] {
            XCTAssertTrue(control.isHittable, "\(control.label) can be tapped.")
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, "\(control.label) is at least 44 points wide.")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(control.label) is at least 44 points high.")
        }

        record.tap()
        XCTAssertTrue(app.staticTexts["Recording. Typing waits until you stop."].waitForExistence(timeout: limit))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertFalse(segment(line, in: app).exists, "The recording does not join the earlier note.")
        let stop = stopButton(in: app)
        waitForElapsedTime(on: stop)
        stop.tap()
        XCTAssertTrue(segment("a scripted transcript of a recording", in: app).waitForExistence(timeout: limit))
        XCTAssertFalse(segment(line, in: app).exists)

        showNotes(in: app, keyboardVisible: nil)
        let transcript = NSPredicate(format: "label CONTAINS %@", "a scripted transcript of a recording")
        XCTAssertTrue(app.buttons.containing(transcript).firstMatch.waitForExistence(timeout: limit))
        let first = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", line)).firstMatch
        XCTAssertTrue(first.exists)
        XCTAssertFalse(first.label.contains("a scripted transcript"))
    }

    @MainActor
    func testCaptureKeepsItsControlsAboveTheKeyboard() throws {
        let app = KnotLauncher.launch(.preview)
        assertCaptureIsReady(in: app)
        let keyboard = app.keyboards.firstMatch
        let record = captureControl("Record", in: app)
        let newNote = captureControl("New note", in: app)
        app.typeText("Ask for the roof estimate.")
        XCTAssertTrue(newNote.waitForExistence(timeout: limit))
        XCTAssertTrue(newNote.isHittable)
        XCTAssertTrue(record.isHittable)
        XCTAssertEqual(newNote.frame.width, record.frame.width, accuracy: 1)
        XCTAssertEqual(newNote.frame.height, record.frame.height, accuracy: 1)
        for control in [newNote, record] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, "\(control.label) is at least 44 points wide.")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(control.label) is at least 44 points high.")
        }
        XCTAssertLessThanOrEqual(newNote.frame.maxY, keyboard.frame.minY)
        XCTAssertLessThanOrEqual(record.frame.maxY, keyboard.frame.minY)
        let controls = XCTAttachment(screenshot: app.screenshot())
        let size = UIApplication.shared.preferredContentSizeCategory
        XCTAssertTrue(size == .large || size == .accessibilityExtraExtraExtraLarge)
        controls.name = "capture-keyboard-controls-live-light-\(size == .large ? "default" : "ax5")"
        controls.lifetime = .keepAlways
        add(controls)
        try app.auditAccessibility()
    }

    /// `live-smoke-type-kill-relaunch-read-iphone`: on `.live` with a temporary store, type,
    /// kill, relaunch, read (docs/architecture.md §17), with the accessibility audit.
    ///
    /// The first launch types into a store it has just created, so the first keystrokes can
    /// meet a store that is not open yet and go by `Inbox/`, which the relaunch's launch
    /// sequence ingests. Before the kill, the app goes to the background, which flushes the
    /// text through the model and ends the capture (§4.1); the field empties only once the
    /// engine has answered that end. So the kill comes after the line is durable, by an order
    /// the test observes and not by a time.
    @MainActor
    func testLiveTypeKillRelaunchRead() throws {
        let line = "A synthetic line that outlives a kill"
        let app = KnotLauncher.application(.live(temporaryStore: KnotLauncher.newTemporaryStore()))
        app.launch()

        let field = captureField(in: app)
        assertCaptureIsReady(in: app)
        app.typeText(line)
        XCTAssertEqual(field.value as? String, line)
        try app.auditAccessibility()

        XCUIDevice.shared.press(.home)
        app.activate()
        let ended = expectation(for: NSPredicate(format: "value != %@", line), evaluatedWith: field)
        wait(for: [ended], timeout: limit)

        // Kill, then relaunch on the same temporary store: the application keeps its arguments.
        app.terminate()
        app.launch()
        XCTAssertTrue(captureField(in: app).waitForExistence(timeout: limit), "The relaunch shows the capture surface.")
        try assertStreamShows(line, in: app)
    }

    @MainActor
    func testRecordsInjectedAudioAndShowsItsVoiceSegment() throws {
        let app = KnotLauncher.launch(.preview)
        let stop = startRecording(in: app)
        XCTAssertTrue(stop.waitForExistence(timeout: limit))
        XCTAssertTrue(captureField(in: app).waitForNonExistence(timeout: limit))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: limit))
        try app.auditAccessibility()

        waitForElapsedTime(on: stop)
        stop.tap()
        XCTAssertTrue(segment("a scripted transcript of a recording", in: app).waitForExistence(timeout: limit))
        try app.auditAccessibility()
    }

    @MainActor
    func testOpeningANoteKeepsItsKeyboardDownAndItsRecordingTrackAllowsScrolling() throws {
        let app = KnotLauncher.application(.preview)
        app.launchEnvironment["KNOT_PREVIEW_SCROLL_RECORDING"] = "1"
        app.launch()
        // At the audit's larger text sizes, a long note's lines can run under the floating controls.
        // The detector reads the cut glyphs as text without an accessibility element.
        try assertStreamShows("Synthetic speech follow-up", in: app)
        let note = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Synthetic speech follow-up"))
            .firstMatch
        note.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: limit))

        let track = app.descendants(matching: .any).matching(identifier: "recording.position").firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: limit))
        app.buttons["Play"].tap()
        let pause = app.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: limit))
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: limit))
        XCTAssertTrue(track.isHittable)
        let trackY = track.frame.midY
        let initialPosition = try XCTUnwrap(track.value as? String)
        XCTAssertEqual(initialPosition, "0:00 / 0:42")
        let start = track.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -160)))

        XCTAssertTrue(!track.isHittable || track.frame.midY < trackY - 20)
        if !track.isHittable { app.scrollViews.firstMatch.swipeDown() }
        XCTAssertTrue(track.isHittable)
        XCTAssertEqual(track.value as? String, initialPosition)
        let left = track.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let right = track.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        left.press(forDuration: 0.1, thenDragTo: right)
        let sought = NSPredicate(format: "exists == YES AND value MATCHES %@", "0:(0[1-9]|[1-3][0-9]|4[0-2]) / 0:42")
        XCTAssertTrue(
            waitFor(sought, on: track),
            "The recording track still exists and reports a positive position within the same 42-second recording.")
    }

    @MainActor
    func testNotesShowsLiveRecordingAfterClosingCapture() throws {
        let app = KnotLauncher.launch(.preview)
        let notice = app.buttons["shell.recordingNotice"]
        XCTAssertFalse(notice.exists)
        let stop = startRecording(in: app)
        XCTAssertTrue(stop.waitForExistence(timeout: limit))
        let newNote = captureControl("New note", in: app)
        XCTAssertTrue(newNote.exists)
        XCTAssertFalse(newNote.isEnabled)
        showNotes(in: app, keyboardVisible: false)

        XCTAssertTrue(notice.waitForExistence(timeout: limit))
        XCTAssertTrue(stop.waitForNonExistence(timeout: limit))
        // Record on Notes shows the same recording, and stops it.
        let record = app.buttons["shell.record"]
        keepScreenshot("Notes while recording", of: app)
        XCTAssertTrue(record.label.hasPrefix("Stop recording"))
        XCTAssertTrue(record.isHittable)
        XCTAssertGreaterThanOrEqual(record.frame.width, 44)
        XCTAssertGreaterThanOrEqual(record.frame.height, 44)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: limit))
        XCTAssertTrue(notice.label.hasPrefix("Recording, "))
        XCTAssertTrue(notice.label.hasSuffix(", Show"))
        XCTAssertGreaterThanOrEqual(notice.frame.height, 44)
        try app.auditAccessibility()

        notice.tap()
        XCTAssertTrue(app.staticTexts["Recording. Typing waits until you stop."].waitForExistence(timeout: limit))
        showNotes(in: app, keyboardVisible: false)
        waitForElapsedTime(on: record)
        record.tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: limit))
        XCTAssertTrue(app.buttons["shell.compose"].isHittable, "Stopping on Notes opens no sheet.")
        let transcript = NSPredicate(format: "label CONTAINS %@", "a scripted transcript of a recording")
        XCTAssertTrue(app.buttons.containing(transcript).firstMatch.waitForExistence(timeout: limit))
    }

    @MainActor
    func testSearchDeleteAndUndoANote() throws {
        let line = "Quartz instruments"
        let app = KnotLauncher.launch(.preview)
        XCTAssertTrue(captureField(in: app).waitForExistence(timeout: limit))
        app.typeText(line)
        try assertStreamShows(line, in: app)
        let search = app.searchFields.firstMatch
        if !search.exists { app.buttons["Search"].tap() }
        XCTAssertTrue(search.waitForExistence(timeout: limit))
        search.tap()
        app.typeText("Quartz")
        let match = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", line)).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: limit))
        match.tap()
        app.buttons["Note actions"].tap()
        app.buttons["Delete note"].tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: limit))
        XCTAssertTrue(match.waitForNonExistence(timeout: limit))
        try app.auditAccessibility()
        undo.tap()
        XCTAssertTrue(match.waitForExistence(timeout: limit))
        try app.auditAccessibility()
    }

    @MainActor
    func testRecentlyDeletedOpensFromNotesAndSettingsAndRestoresANote() throws {
        let line = "A synthetic note to restore"
        let app = KnotLauncher.launch(.preview)
        XCTAssertTrue(captureField(in: app).waitForExistence(timeout: limit))
        app.typeText(line)
        try assertStreamShows(line, in: app)
        let note = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", line)).firstMatch
        note.tap()
        app.buttons["Note actions"].tap()
        app.buttons["Delete note"].tap()
        let notes = app.navigationBars["Notes"]
        XCTAssertTrue(notes.waitForExistence(timeout: limit))
        XCTAssertTrue(note.waitForNonExistence(timeout: limit))
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: limit))

        let recentlyDeleted = app.navigationBars["Recently deleted"]
        let back = recentlyDeleted.buttons.firstMatch
        let restore = app.buttons["Restore \(line)"]
        app.buttons["More"].tap()
        app.buttons["Recently deleted"].tap()
        XCTAssertTrue(recentlyDeleted.waitForExistence(timeout: limit))
        XCTAssertTrue(restore.waitForExistence(timeout: limit))
        try app.auditAccessibility()
        back.tap()
        XCTAssertTrue(notes.waitForExistence(timeout: limit))

        app.buttons["More"].tap()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: limit))
        let settingsRow = app.buttons["Recently deleted"]
        XCTAssertTrue(waitFor(NSPredicate(format: "exists == YES AND enabled == YES"), on: settingsRow))
        settingsRow.tap()
        XCTAssertTrue(recentlyDeleted.waitForExistence(timeout: limit))
        XCTAssertTrue(restore.waitForExistence(timeout: limit))
        restore.tap()
        XCTAssertTrue(app.staticTexts["No recently deleted notes"].waitForExistence(timeout: limit))
        back.tap()
        XCTAssertTrue(note.waitForExistence(timeout: limit))
        XCTAssertTrue(undo.waitForNonExistence(timeout: limit))
    }

    @MainActor
    func testAboutRemainsReachableWhenTheStoreCannotOpen() throws {
        let app = KnotLauncher.launch(.live(temporaryStore: "invalid/store"))
        showNotes(in: app, keyboardVisible: nil)
        app.buttons["More"].tap()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["Settings can’t be read right now."].waitForExistence(timeout: limit))
        let about = app.buttons["About"]
        XCTAssertTrue(about.exists)
        XCTAssertTrue(about.isEnabled)
        XCTAssertFalse(app.buttons["Recently deleted"].isEnabled)
        XCTAssertFalse(app.buttons["Export all notes…"].isEnabled)
        about.tap()
        XCTAssertTrue(app.navigationBars["About Knot"].waitForExistence(timeout: limit))
        for title in ["Export diagnostics…", "Export store…", "Restore a kept copy…"] {
            let action = app.buttons[title]
            XCTAssertTrue(action.exists, title)
            XCTAssertTrue(action.isEnabled, title)
        }
        try app.auditAccessibility()
    }

    /// `ui-smoke-move-segment-and-undo-iphone`
    @MainActor
    func testMovesASegmentAndUndoesTheMove() throws {
        let app = KnotLauncher.launch(.preview)
        let first = "First synthetic segment"
        let second = "Second synthetic segment"
        try openTwoSegmentNote(first, second, in: app)
        if UIDevice.current.userInterfaceIdiom == .pad {
            let menus = app.buttons.matching(identifier: "Segment actions")
            XCTAssertTrue(menus.element(boundBy: 1).waitForExistence(timeout: limit))
            menus.element(boundBy: 1).tap()
        } else {
            let secondSegment = segment(second, in: app)
            XCTAssertTrue(secondSegment.waitForExistence(timeout: limit))
            secondSegment.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).press(forDuration: 1)
        }
        app.buttons["Move to its own note"].tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: limit))
        XCTAssertTrue(segment(second, in: app).waitForNonExistence(timeout: limit))
        XCTAssertTrue(segment(first, in: app).exists)
        undo.tap()
        XCTAssertTrue(segment(second, in: app).waitForExistence(timeout: limit))
        try app.auditAccessibility()
    }

    @MainActor
    func testSegmentsHaveIndependentEditors() throws {
        let app = KnotLauncher.launch(.preview)
        let first = "First editable segment"
        let second = "Second editable segment"
        let changed = "Changed segment"
        try openTwoSegmentNote(first, second, in: app)

        let editors = app.textFields.matching(identifier: "Typed")
        let untouched = editors.element(boundBy: 0)
        let editor = editors.element(boundBy: 1)
        XCTAssertTrue(editor.waitForExistence(timeout: limit))
        tapCaptureControl(
            editor, named: "Second segment editor", in: app, keyboardVisible: nil,
            expecting: "keyboard focus in the second segment"
        ) {
            editor.exists && (editor.value(forKey: "hasKeyboardFocus") as? Bool == true)
        }
        XCTAssertEqual(editor.value as? String, second)
        // A triple tap selects the fixture's single paragraph inside this editor.
        editor.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        editor.typeText(changed)

        XCTAssertEqual(editor.value as? String, changed, "The focused edit replaces the second segment.")
        XCTAssertEqual(untouched.value as? String, first, "The first segment is unchanged while the second is edited.")
        tapCaptureControl(
            untouched, named: "First segment editor", in: app, keyboardVisible: nil,
            expecting: "keyboard focus to move from the second segment to the first"
        ) {
            untouched.exists && (untouched.value(forKey: "hasKeyboardFocus") as? Bool == true)
                && editor.exists && (editor.value(forKey: "hasKeyboardFocus") as? Bool == false)
        }
        XCTAssertEqual(editor.value as? String, changed)
        XCTAssertEqual(untouched.value as? String, first)
        try app.auditAccessibility()

        app.navigationBars.buttons["Notes"].tap()
        let updatedNote = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", changed)).firstMatch
        XCTAssertTrue(updatedNote.waitForExistence(timeout: limit), "The Notes row shows the saved edit.")
        updatedNote.tap()
        XCTAssertTrue(segment(changed, in: app).waitForExistence(timeout: limit))
        XCTAssertTrue(segment(first, in: app).exists)
    }

    /// `ui-late-capture-through-preview-iphone`
    @MainActor
    func testPreviewShowsALateArrivalUntilItsNoteOpens() throws {
        let app = KnotLauncher.application(.preview)
        app.launchEnvironment["KNOT_PREVIEW_LATE_CAPTURE"] = "1"
        app.launch()
        try assertStreamShows("A synthetic late arrival", in: app)
        let notice = app.staticTexts["A capture arrived."]
        XCTAssertTrue(notice.waitForExistence(timeout: limit))
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "A synthetic late arrival"))
            .firstMatch
        XCTAssertTrue(row.label.contains("Arrived"))
        row.tap()
        XCTAssertTrue(segment("A synthetic late arrival", in: app).waitForExistence(timeout: limit))
        app.navigationBars.buttons["Notes"].tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: limit))
        XCTAssertFalse(row.label.contains("Arrived"))
        try app.auditAccessibility()
    }

    @MainActor
    func testSearchLinkShowsFocusedSearchOverNotes() throws {
        let app = KnotLauncher.application(.preview)
        app.launchEnvironment["KNOT_PREVIEW_LATE_CAPTURE"] = "1"
        let url = try XCTUnwrap(URL(string: "knot-dev://search"))
        app.open(url)
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: limit))
        XCTAssertTrue(captureField(in: app).waitForNonExistence(timeout: limit))
        app.typeText("synthetic late")
        XCTAssertEqual(search.value as? String, "synthetic late")
        let previewNote = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "A synthetic late arrival"))
            .firstMatch
        XCTAssertTrue(previewNote.waitForExistence(timeout: limit))
        try app.auditAccessibility()
    }

    @MainActor
    func testAuditsTheFirstRunAndSettingsScreens() throws {
        let app = KnotLauncher.launch(.preview)
        showNotes(in: app)
        XCTAssertTrue(app.staticTexts["No notes yet."].waitForExistence(timeout: limit))
        XCTAssertTrue(app.buttons["Dismiss Add a Lock Screen control"].exists)
        try XCTContext.runActivity(named: "Audit first-run Notes") { _ in try app.auditAccessibility() }

        app.buttons["More"].tap()
        app.buttons["Settings"].tap()
        let settings = app.navigationBars["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: limit))
        let about = app.buttons["About"]
        XCTAssertTrue(about.waitForExistence(timeout: limit))
        XCTAssertTrue(about.isEnabled)
        try XCTContext.runActivity(named: "Audit Settings") { _ in try app.auditAccessibility() }

        let variant = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "English variant")).firstMatch
        XCTAssertTrue(variant.waitForExistence(timeout: limit))
        XCTAssertEqual(variant.value as? String, "Follow the region")
        variant.tap()
        let unitedKingdom = app.descendants(matching: .any).matching(identifier: "UK").firstMatch
        XCTAssertTrue(unitedKingdom.waitForExistence(timeout: limit))
        try XCTContext.runActivity(named: "Audit English variant choices") { _ in
            // The native menu covers part of the Settings controls. The settled form's audits
            // measure their contrast without the menu over them.
            try app.auditAccessibility(types: .all.subtracting(.contrast))
        }
        if !unitedKingdom.exists {
            variant.tap()
            XCTAssertTrue(
                unitedKingdom.waitForExistence(timeout: limit), "The reopened English variant picker shows UK.")
        }
        unitedKingdom.tap()
        XCTAssertTrue(
            waitFor(NSPredicate(format: "exists == YES AND value == %@", "UK"), on: variant),
            "The English variant row shows UK after the setting is saved.")
        try app.auditAccessibility()

        about.tap()
        let aboutPage = app.navigationBars["About Knot"]
        XCTAssertTrue(aboutPage.waitForExistence(timeout: limit))
        try app.auditAccessibility()
        aboutPage.buttons["Settings"].tap()
        app.buttons["Export all notes…"].tap()
        XCTAssertTrue(app.buttons["Choose a folder…"].waitForExistence(timeout: limit))
        try app.auditAccessibility()
    }

    @MainActor
    func testFirstRunSetupRowOpensItsSheet() throws {
        let app = KnotLauncher.launch(.preview)
        showNotes(in: app)
        XCTAssertTrue(app.staticTexts["No notes yet."].waitForExistence(timeout: limit))
        app.buttons["Add a Lock Screen control"].tap()
        XCTAssertTrue(app.navigationBars["Add a Lock Screen control"].waitForExistence(timeout: limit))
        try app.auditAccessibility()
    }

    @MainActor
    func testSettingsActionButtonRowOpensItsSheet() throws {
        let app = KnotLauncher.launch(.preview)
        showNotes(in: app)
        app.buttons["More"].tap()
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: limit))
        let about = app.buttons["About"]
        XCTAssertTrue(about.waitForExistence(timeout: limit))
        XCTAssertTrue(about.isEnabled)
        let actionButtonSetup = app.buttons["Action Button setup"]
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertFalse(actionButtonSetup.exists)
            return
        }
        actionButtonSetup.tap()
        XCTAssertTrue(app.navigationBars["Record with the Action Button"].waitForExistence(timeout: limit))
        try app.auditAccessibility()
    }

    // MARK: Helpers

    @MainActor
    private func captureField(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["Capture field"]
    }

    @MainActor
    private func assertCaptureIsReady(in app: XCUIApplication) {
        XCTAssertTrue(captureField(in: app).waitForExistence(timeout: limit))
        XCTAssertTrue(app.buttons["shell.notes"].exists)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: limit))
    }

    @MainActor
    private func segment(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "value == %@", text)).firstMatch
    }

    @MainActor
    private func openTwoSegmentNote(_ first: String, _ second: String, in app: XCUIApplication) throws {
        let field = captureField(in: app)
        XCTAssertTrue(field.waitForExistence(timeout: limit))
        app.typeText(first)
        app.typeKey(.return, modifierFlags: .command)
        let saved = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ AND value == %@", "Typed", first)
        ).firstMatch
        let hasDraft = { field.exists && field.value as? String == first && !saved.exists }
        let needsTap = hasDraft()
        if needsTap {
            tapCaptureControl(
                app.navigationBars.buttons["Done"], named: "Done", in: app, keyboardVisible: true,
                expecting: "the first saved typed segment before the next capture starts", while: hasDraft
            ) {
                saved.exists
            }
        }
        let route = needsTap ? "the settled Done tap" : "Command-Return"
        XCTAssertTrue(
            saved.waitForExistence(timeout: limit),
            "Ending the first capture via \(route) must show its saved typed segment before the next capture starts.")
        let keyboard = app.keyboards.firstMatch
        if !keyboard.exists {
            tapCaptureControl(field, named: "Capture field", in: app, keyboardVisible: false, expecting: "the keyboard")
            {
                keyboard.exists
            }
        }
        app.typeText(second)
        try assertStreamShows(second, in: app)
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", second)).firstMatch.tap()
    }

    @MainActor
    private func waitFor(_ predicate: NSPredicate, on object: Any? = nil) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: object)
        return XCTWaiter.wait(for: [expectation], timeout: limit) == .completed
    }

    @MainActor
    private func stopButton(in app: XCUIApplication) -> XCUIElement {
        captureControl("Stop recording", in: app)
    }

    /// A control of the capture sheet, by the start of its label. Notes stays in the tree behind
    /// the sheet, with a New note and a Record of its own.
    @MainActor
    private func captureControl(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@ AND NOT identifier BEGINSWITH %@", label, "shell.")
        ).firstMatch
    }

    /// The visible elapsed time is the witness that the stop which follows is a deliberate one.
    @MainActor
    private func waitForElapsedTime(on stop: XCUIElement) {
        let elapsed = expectation(
            for: NSPredicate(format: "label BEGINSWITH %@ AND NOT label ENDSWITH %@", "Stop recording,", "0:00"),
            evaluatedWith: stop)
        wait(for: [elapsed], timeout: limit)
    }

    @MainActor
    private func keepScreenshot(_ name: String, of app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    private func startRecording(in app: XCUIApplication) -> XCUIElement {
        let stop = stopButton(in: app)
        tapCaptureControl(
            captureControl("Record", in: app), named: "Record", in: app, keyboardVisible: true,
            expecting: "Stop recording"
        ) {
            stop.isHittable
        }
        return stop
    }

    @MainActor
    private func showNotes(in app: XCUIApplication, keyboardVisible: Bool? = true) {
        let notes = app.buttons["shell.notes"]
        let compose = app.buttons["shell.compose"]
        tapCaptureControl(
            notes, named: "Notes", in: app, keyboardVisible: keyboardVisible,
            expecting: "the Notes stream after the capture sheet closes"
        ) {
            !notes.exists && compose.isHittable
        }
    }

    @MainActor
    private func tapCaptureControl(
        _ control: XCUIElement, named controlName: String, in app: XCUIApplication, keyboardVisible: Bool?,
        expecting destinationName: String, while canTap: @escaping () -> Bool = { true },
        reachedDestination: @escaping () -> Bool
    ) {
        let message = "Tapping \(controlName) shows \(destinationName)."
        let keyboard = app.keyboards.firstMatch
        for _ in 0..<3 {
            // A missed tap can leave the sheet in place, but neither a moving sheet nor a
            // transition whose source control is gone can authorize another tap.
            var previousFrame: CGRect?
            var previousKeyboard: Bool?
            let settled = NSPredicate { _, _ in
                if reachedDestination() { return true }
                let visible = keyboard.exists
                guard canTap(), control.isHittable, control.isEnabled,
                    keyboardVisible == nil || keyboardVisible == visible
                else {
                    previousFrame = nil
                    previousKeyboard = nil
                    return false
                }
                let frame = control.frame
                defer {
                    previousFrame = frame
                    previousKeyboard = visible
                }
                return !frame.isEmpty && previousFrame == frame && previousKeyboard == visible
            }
            guard waitFor(settled) else { break }
            if reachedDestination() { return }
            guard canTap(), control.isHittable, control.isEnabled else { break }
            control.tap()
        }
        XCTAssertTrue(waitFor(NSPredicate { _, _ in reachedDestination() }), message)
    }

    /// Opens the stream and finds the row of `line`, then audits the stream.
    @MainActor
    private func assertStreamShows(_ line: String, in app: XCUIApplication) throws {
        let start = ContinuousClock.now
        showNotes(in: app)
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", line)).firstMatch
        let rowAppeared = row.waitForExistence(timeout: limit)
        if start.duration(to: .now) > .seconds(10) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Slow transition to Notes"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "Slow transition to Notes accessibility hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
        }
        XCTAssertTrue(rowAppeared, "The stream shows the typed line.")
        try app.auditAccessibility()
    }
}
