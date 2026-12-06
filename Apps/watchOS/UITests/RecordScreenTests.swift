import XCTest

/// The record screen on the preview environment: the scripted recorder and the fake link, with
/// the real coordinator over them (docs/architecture.md §16). Each press's date comes from a
/// fixed step, so the one-second rule rests on no time of the test's own. Every test ends with
/// the system's accessibility audit.
final class RecordScreenTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// The app on the preview environment, with each press dated `gap` seconds after the one
    /// before.
    @MainActor
    func launchPreview(
        gap: Double, _ more: [String] = [], scenario: WatchPreview.Scenario? = nil
    ) -> XCUIApplication {
        XCUIApplication.launchedWatch(previewArguments(gap: gap, scenario: scenario) + more)
    }

    private func previewArguments(gap: Double, scenario: WatchPreview.Scenario?) -> [String] {
        [WatchLaunch.previewArgument] + (scenario.map { [$0.rawValue] } ?? [])
            + [WatchLaunch.pressGapArgument, "\(gap)"]
    }

    @MainActor
    private func status(_ app: XCUIApplication, is text: String) -> Bool {
        waitForLabel(app.staticTexts["knot.status"], text)
    }

    @MainActor
    func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 30) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout)
            == .completed
    }

    @MainActor
    func testRecordScreenCentersItsControlsAndText() throws {
        let app = launchPreview(gap: 2)
        // Match the suite's ten-minute allowance while waiting for observable states.
        let timeout: TimeInterval = 600
        let window = app.windows.firstMatch
        let record = app.buttons["knot.record"]
        XCTAssertTrue(waitForLabel(record, "Record", timeout: timeout))
        XCTAssertTrue(window.exists)
        attachScreen(app, named: "Watch idle")
        assertCentered(record, in: window, phase: "idle")

        record.tap()
        let status = app.staticTexts["knot.status"]
        let placement = app.staticTexts["knot.placement"]
        XCTAssertTrue(waitForLabel(record, "Stop recording", timeout: timeout))
        XCTAssertTrue(waitForLabel(status, "Recording", timeout: timeout))
        XCTAssertTrue(waitForLabel(placement, "Starts a new note", timeout: timeout))
        attachScreen(app, named: "Watch recording")
        assertCentered(record, in: window, phase: "recording")
        assertCentered(status, in: window, phase: "recording")
        assertCentered(placement, in: window, phase: "recording")
        try app.auditAccessibility()

        record.tap()
        XCTAssertTrue(waitForLabel(status, "Saved", timeout: timeout))
    }

    @MainActor
    private func assertCentered(
        _ element: XCUIElement, in window: XCUIElement, phase: String, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            element.frame.midX, window.frame.midX, accuracy: 1,
            "\(element.identifier) should be horizontally centered while \(phase)", file: file, line: line)
    }

    @MainActor
    private func attachScreen(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testTwoPressesMoreThanASecondApartSave() throws {
        let app = launchPreview(gap: 2)
        let record = app.buttons["knot.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 30))
        XCTAssertEqual(record.label, "Record")
        XCTAssertFalse(app.staticTexts["knot.status"].exists, "Nothing is said before the first press.")
        record.tap()
        XCTAssertTrue(waitForLabel(record, "Stop recording"))
        XCTAssertTrue(status(app, is: "Recording"))
        XCTAssertTrue(waitForLabel(app.staticTexts["knot.placement"], "Starts a new note"))
        XCTAssertTrue(app.staticTexts["knot.timer"].exists)
        try app.auditAccessibility()
        record.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["knot.status"], "Saved"))
        XCTAssertTrue(waitForLabel(record, "Saved"))
        try app.auditAccessibility()
    }

    @MainActor
    func testASecondPressWithinASecondKeepsNothing() throws {
        let app = launchPreview(gap: 0.2)
        let record = app.buttons["knot.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 30))
        record.tap()
        XCTAssertTrue(waitForLabel(record, "Stop recording"))
        record.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["knot.status"], "Too short. Nothing was kept."))
        XCTAssertTrue(waitForLabel(record, "Record"))
        try app.auditAccessibility()
    }

    @MainActor
    func testARecordingThatCannotStartSaysWhy() throws {
        let app = launchPreview(gap: 2, [WatchLaunch.startFailsArgument])
        let record = app.buttons["knot.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 30))
        record.tap()
        XCTAssertTrue(status(app, is: "Couldn’t start."))
        let detail = app.staticTexts["knot.status.detail"]
        XCTAssertTrue(waitForLabel(detail, "Allow the microphone in Settings."))
        assertCentered(app.staticTexts["knot.status"], in: app.windows.firstMatch, phase: "failed to start")
        assertCentered(detail, in: app.windows.firstMatch, phase: "failed to start")
        assertCentered(record, in: app.windows.firstMatch, phase: "failed to start")
        XCTAssertEqual(record.label, "Record", "Nothing implies that Knot records.")
        try app.auditAccessibility()
        // The next press starts, as the failure was for one start only.
        record.tap()
        XCTAssertTrue(waitForLabel(record, "Stop recording"), app.staticTexts["knot.status"].label)
        XCTAssertTrue(status(app, is: "Recording"))
        record.tap()
        XCTAssertTrue(status(app, is: "Saved"))
    }
}

extension RecordScreenTests {
    @MainActor
    func testARecordingThatStopsByItselfSaysWhyAndIsSaved() throws {
        let app = launchPreview(gap: 2, [WatchLaunch.endsAtLimitArgument])
        let record = app.buttons["knot.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 30))
        record.tap()
        XCTAssertTrue(status(app, is: "Saved"))
        XCTAssertTrue(waitForLabel(app.staticTexts["knot.status.detail"], "Stopped at 30 minutes."))
        XCTAssertTrue(waitForLabel(record, "Saved"))
        try app.auditAccessibility()
    }
}

extension RecordScreenTests {
    /// A recording ends by itself and is reported only once it is converted, by when a tap has
    /// started the next one. The control stays the live recording's, and the words say that Knot
    /// is recording, and then what became of the one before.
    @MainActor
    func testAnEndReportedWhileTheNextRecordingIsLiveLeavesTheControlRecording() throws {
        let app = launchPreview(gap: 2, [WatchLaunch.holdsFirstConversionArgument])
        let record = app.buttons["knot.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 30))
        record.tap()
        // Conversion cannot finish before the next start. The immediate reason must be visible.
        let detail = app.staticTexts["knot.status.detail"]
        XCTAssertTrue(status(app, is: "Recording stopped."))
        XCTAssertTrue(waitForLabel(detail, "Stopped at 30 minutes."))
        XCTAssertTrue(waitForLabel(record, "Record"))
        try app.auditAccessibility()
        record.tap()
        XCTAssertTrue(status(app, is: "Recording"))
        XCTAssertTrue(waitForLabel(detail, "Previous recording: Stopped at 30 minutes. Saved"))
        XCTAssertTrue(waitForLabel(record, "Stop recording"))
        try app.auditAccessibility()
        // Finish the second recording before XCTest tears down the Watch app.
        record.tap()
        XCTAssertTrue(status(app, is: "Saved"))
    }
}

extension RecordScreenTests {
    @MainActor
    func testComplicationRouteStartsAndShowsTheAppendForecast() throws {
        // Exercise the same URL handler as the complication with synthetic capture input.
        let app = launchPreview(gap: 2, scenario: .appendForecast)
        let record = app.buttons["knot.record"]
        XCTAssertTrue(waitForLabel(record, "Stop recording"))
        XCTAssertTrue(waitForLabel(app.staticTexts["knot.placement"], "Continues a note"))
        try app.auditAccessibility()
        record.tap()
        XCTAssertTrue(status(app, is: "Saved"))
    }

    @MainActor
    func testLowSpaceWarnsAndRecorderCanRefuseTheStart() throws {
        let app = launchPreview(gap: 2, [WatchLaunch.startFailsArgument], scenario: .lowStorage)
        XCTAssertTrue(app.descendants(matching: .any)["knot.storage"].firstMatch.waitForExistence(timeout: 30))
        app.buttons["knot.record"].tap()
        XCTAssertTrue(status(app, is: "Couldn’t start."))
        XCTAssertTrue(waitForLabel(app.staticTexts["knot.status.detail"], "There isn’t enough space on this Watch."))
        try app.auditAccessibility()
    }

    @MainActor
    func testDirectionalRecordingControlIsSafeToRepeat() throws {
        let app = launchPreview(gap: 2, scenario: .directionalIntents)
        XCTAssertTrue(app.staticTexts["Directional recording passed"].waitForExistence(timeout: 30))
        try app.auditAccessibility()
    }
}

/// The smoke test on the real composition: the live recorder, the coordinator and the outbox,
/// on injected audio and a temporary store, since a simulator refuses the microphone
/// (docs/architecture.md §8). Press, wait over a second, press, and "Saved" is on the screen.
/// The screen of that launch says what the composition wired, and the test reads it before the
/// first press and after "Saved", so that it fails when another recorder, link or store is
/// composed (named test `live-smoke-record-saved-watch`).
final class RealCompositionSmokeTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testARecordingOnTheRealCompositionIsSaved() throws {
        let app = XCUIApplication.launchedWatch([WatchLaunch.injectedAudioArgument])
        let record = app.buttons["knot.record"]
        let status = app.staticTexts["knot.status"]
        let composition = app.staticTexts["knot.composition"]
        let suite = app.staticTexts["knot.recording-suite"]
        XCTAssertTrue(waitForLabel(record, "Record"))
        XCTAssertTrue(waitForLabel(composition, Self.composed(outbox: 0)), composition.label)
        XCTAssertTrue(waitForLabel(suite, "Recording suite idle"))
        record.tap()
        XCTAssertTrue(waitForLabel(record, "Stop recording"))
        XCTAssertTrue(waitForLabel(status, "Recording"))
        XCTAssertTrue(waitForLabel(suite, "Recording suite live, expires"))
        try app.auditAccessibility()
        // The second press comes more than a second after the first. A wait of at least that
        // long is all this needs: a loaded Mac only makes it longer.
        let atLeastASecond = XCTestExpectation(description: "over a second passes")
        atLeastASecond.isInverted = true
        _ = XCTWaiter().wait(for: [atLeastASecond], timeout: 1.5)
        record.tap()
        XCTAssertTrue(waitForLabel(status, "Saved"))
        XCTAssertTrue(waitForLabel(record, "Saved"))
        XCTAssertTrue(waitForLabel(composition, Self.composed(outbox: 1)), composition.label)
        XCTAssertTrue(waitForLabel(suite, "Recording suite idle"))
        try app.auditAccessibility()
    }

    /// The live recorder, the link over the stand-in for an iPhone out of reach, the outbox
    /// holding `outbox` items, under the system's temporary folder.
    static func composed(outbox: Int) -> String {
        "LiveRecorder; OutboxLink over UnreachableIPhoneTransport; outbox \(outbox); temporary store yes"
    }

    @MainActor
    private func waitForLabel(_ element: XCUIElement, _ label: String) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: 60)
            == .completed
    }
}

extension XCUIApplication {
    /// The settings of the test run that the app takes too: the strict cooperative pool, which
    /// makes a blocked thread of Swift's pool show up as a hang in the app as in a package test.
    static let forwardedEnvironment = ["LIBDISPATCH_COOPERATIVE_POOL_STRICT"]

    /// The Watch app, launched with `arguments` and the forwarded settings of this run.
    @MainActor
    static func launchedWatch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = arguments
        let environment = ProcessInfo.processInfo.environment
        for name in forwardedEnvironment {
            if let value = environment[name] { app.launchEnvironment[name] = value }
        }
        app.launch()
        return app
    }
}

/// The launch arguments: only a debug build honours them.
final class WatchLaunchTests: XCTestCase {
    func testAReleaseBuildIgnoresEveryArgument() {
        let every = [
            WatchLaunch.previewArgument, WatchLaunch.injectedAudioArgument, WatchLaunch.startFailsArgument,
            WatchLaunch.endsAtLimitArgument, WatchLaunch.holdsFirstConversionArgument,
            WatchLaunch.pressGapArgument, "2", WatchPreview.Scenario.lowStorage.rawValue,
        ]
        XCTAssertEqual(WatchLaunch.mode(arguments: every, honoursDebugArguments: false), .live)
        XCTAssertEqual(WatchLaunch.mode(arguments: [WatchLaunch.previewArgument], honoursDebugArguments: false), .live)
        XCTAssertEqual(
            WatchLaunch.mode(arguments: [WatchLaunch.injectedAudioArgument], honoursDebugArguments: false), .live)
    }

    func testADebugBuildHonoursThem() {
        XCTAssertEqual(WatchLaunch.mode(arguments: [], honoursDebugArguments: true), .live)
        XCTAssertEqual(
            WatchLaunch.mode(arguments: [WatchLaunch.injectedAudioArgument], honoursDebugArguments: true),
            .injectedAudio)
        XCTAssertEqual(
            WatchLaunch.mode(arguments: [WatchLaunch.previewArgument], honoursDebugArguments: true),
            .preview(WatchPreview()))
        XCTAssertEqual(
            WatchLaunch.mode(
                arguments: [
                    WatchLaunch.previewArgument, WatchLaunch.startFailsArgument, WatchLaunch.pressGapArgument, "0.2",
                ],
                honoursDebugArguments: true),
            .preview(WatchPreview(startFails: true, pressGap: 0.2)))
        XCTAssertEqual(
            WatchLaunch.mode(
                arguments: [WatchLaunch.previewArgument, WatchLaunch.endsAtLimitArgument], honoursDebugArguments: true),
            .preview(WatchPreview(endsAtLimit: true)))
        // A gap that is not a number of seconds is left out.
        XCTAssertEqual(
            WatchLaunch.mode(
                arguments: [WatchLaunch.previewArgument, WatchLaunch.pressGapArgument, "-1"],
                honoursDebugArguments: true),
            .preview(WatchPreview()))
    }
}
