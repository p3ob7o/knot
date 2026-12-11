import XCTest

/// Reads Settings from the accessibility tree. The `command-line-settings` scenario of
/// `.preview` turns command-line access on and opens Settings through the scene's own action,
/// so the test synthesizes no event (WP-33b).
final class MacSettingsTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testCommandLineRowInstallsWithoutShellCommands() throws {
        let app = KnotLauncher.application(.preview)
        app.launchArguments.append("command-line-settings")
        app.launch()
        defer { app.terminate() }

        let row = app.descendants(matching: .any).matching(identifier: "settings.command-line").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30))
        // `.preview` keeps no bookmark, so nothing is installed yet and the row offers to install.
        let installed = NSPredicate(
            format: "value CONTAINS %@ OR label CONTAINS %@", "command isn’t installed", "command isn’t installed")
        let status = row.staticTexts.matching(installed).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 30))
        XCTAssertTrue(row.buttons["Install…"].exists)

        let forbidden = ["mcp", "claude", "export PATH", "chmod", "printf", "mkdir", "$HOME", "Copy shell command"]
        let texts = app.staticTexts.allElementsBoundByIndex + app.buttons.allElementsBoundByIndex
        for element in texts {
            let words = [element.label, element.value as? String ?? ""].joined(separator: " ")
            for phrase in forbidden {
                XCTAssertFalse(
                    words.localizedCaseInsensitiveContains(phrase),
                    "Settings shows \"\(phrase)\" in \"\(words)\"")
            }
        }
        try app.auditAccessibility()
    }
}
