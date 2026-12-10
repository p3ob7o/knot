import AppKit
import Carbon
import Foundation
import KnotCore
import KnotUI
import Testing

#if DEBUG || KNOT_FAKES
    import KnotFakes

    /// The capture panel keeps the keyboard focus in its field across New note (⌘N), and Done
    /// (⌘↩) closes it once the capture is saved. The panel's window is a stand-in that never
    /// takes the keyboard and never shows (`TestPanelWindow`), and no event is synthesized: the
    /// tests call what a key reaches.
    @MainActor
    @Suite(.serialized)
    struct CapturePanelFocusTests {
        @Test func newNoteOnAnEmptyFieldKeepsTheFocus() async throws {
            let harness = PanelHarness()
            defer { harness.tearDown() }
            try await harness.showTyping()

            harness.panel.newNote()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.fieldHasFocus && harness.model.fieldAcceptsTyping })
            #expect(harness.panel.isVisible)
        }

        @Test func newNoteAfterTypingKeepsTheFocus() async throws {
            let harness = PanelHarness()
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line before New note")
            await harness.model.settle()

            // ⌘N reaches the panel's window as a key equivalent.
            #expect(harness.window.performKeyEquivalent(with: try Keys.commandN()))
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.fieldHasFocus })
            #expect(harness.model.fieldText.isEmpty)
            #expect(try await harness.storedTexts() == [["A synthetic line before New note"]])
        }

        @Test func newNoteKeepsTheFocusWhileItsEndIsSlow() async throws {
            let gate = EndGate()
            let harness = PanelHarness { HeldEndEngine(base: $0.engine, gate: gate) }
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line saved slowly")
            await harness.model.settle()

            harness.panel.newNote()
            // While the end runs the field takes no typing, and AppKit takes its focus.
            #expect(await FocusProbe.eventually { !harness.fieldHasFocus })
            #expect(!harness.model.fieldAcceptsTyping)

            await gate.release()
            await harness.model.settle()
            #expect(await FocusProbe.eventually { harness.fieldHasFocus })
            #expect(harness.model.fieldText.isEmpty)
            #expect(harness.panel.isVisible)
        }

        @Test func newNoteThatCannotSaveKeepsTheTextAndTheFocus() async throws {
            let harness = PanelHarness { _ in UnavailableCaptureEngine() }
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line that cannot be saved")
            await harness.model.settle()

            harness.panel.newNote()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.fieldHasFocus })
            #expect(harness.model.fieldText == "A synthetic line that cannot be saved")
            guard case .couldNotSave = harness.model.problem else {
                Issue.record("The unsaved line shows no problem.")
                return
            }
        }

        /// The menu bar's New note, and ⌘N while another app is in front: the panel opens and
        /// starts a new note at once.
        @Test func showingThePanelThenNewNoteFocusesTheField() async throws {
            let harness = PanelHarness()
            defer { harness.tearDown() }

            harness.panel.showTyping()
            harness.panel.newNote()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.fieldHasFocus })
            #expect(harness.window.testKey)
        }

        @Test func showingThePanelWithTextThenNewNoteFocusesTheField() async throws {
            let gate = EndGate()
            let harness = PanelHarness { HeldEndEngine(base: $0.engine, gate: gate) }
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line before the menu's New note")
            await harness.model.settle()

            harness.panel.showTyping()
            harness.panel.newNote()
            #expect(await FocusProbe.eventually { !harness.model.fieldAcceptsTyping })
            await gate.release()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.fieldHasFocus })
            #expect(try await harness.storedTexts() == [["A synthetic line before the menu's New note"]])
        }

        @Test func doneSavesTheLineAndClosesThePanel() async throws {
            let harness = PanelHarness()
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line finished with Done")
            await harness.model.settle()

            #expect(harness.window.performKeyEquivalent(with: try Keys.commandReturn()))

            #expect(await FocusProbe.eventually { !harness.panel.isVisible })
            #expect(!harness.window.acceptsKeyboard)
            #expect(!harness.panel.takesKeyboard)
            let first = try #require(try await harness.stream().first)
            #expect(first.liveSegments.map(\.text) == ["A synthetic line finished with Done"])

            // The next opening starts a new note.
            try await harness.showTyping()
            #expect(harness.model.noteID == nil)
            harness.panel.edit("The next synthetic line")
            harness.panel.done()
            #expect(await FocusProbe.eventually { !harness.panel.isVisible })
            let notes = try await harness.stream()
            #expect(notes.count == 2)
            #expect(Set(notes.map(\.note.id)).count == 2)
        }

        @Test func doneOnAnEmptyFieldLeavesNothingAndClosesThePanel() async throws {
            let harness = PanelHarness()
            defer { harness.tearDown() }
            try await harness.showTyping()

            harness.panel.done()

            #expect(await FocusProbe.eventually { !harness.panel.isVisible })
            #expect(!harness.window.acceptsKeyboard)
            #expect(try await harness.stream().isEmpty)
        }

        @Test func doneThatCannotSaveKeepsThePanelTheTextAndTheFocus() async throws {
            let harness = PanelHarness { _ in UnavailableCaptureEngine() }
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line Done cannot save")
            await harness.model.settle()

            harness.panel.done()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.fieldHasFocus })
            #expect(harness.panel.isVisible)
            #expect(harness.window.acceptsKeyboard)
            #expect(harness.model.fieldText == "A synthetic line Done cannot save")
            guard case .couldNotSave = harness.model.problem else {
                Issue.record("The unsaved line shows no problem.")
                return
            }
        }

        @Test func aCloseFromElsewhereThatCannotSaveLeavesTheFocusAlone() async throws {
            let harness = PanelHarness { _ in UnavailableCaptureEngine() }
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line left behind")
            await harness.model.settle()
            let requests = harness.panel.focusRequest

            // A click in another app takes the key window away.
            harness.resignKey()
            await harness.model.settle()
            await FocusProbe.quiet()

            #expect(harness.panel.isVisible)
            #expect(harness.model.fieldText == "A synthetic line left behind")
            #expect(harness.panel.focusRequest == requests)
            #expect(!harness.fieldHasFocus)

            // Coming back to the panel asks for nothing that was left over.
            harness.window.makeKey()
            await FocusProbe.quiet()
            #expect(!harness.fieldHasFocus)
        }

        @Test func aCloseDuringNewNoteDoesNotTakeTheFocusBack() async throws {
            let gate = EndGate()
            let harness = PanelHarness { HeldEndEngine(base: $0.engine, gate: gate) }
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line ended while the panel closes")
            await harness.model.settle()

            harness.panel.newNote()
            #expect(await FocusProbe.eventually { !harness.fieldHasFocus })
            harness.resignKey()
            await gate.release()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { !harness.panel.isVisible })
            await FocusProbe.quiet()
            #expect(!harness.panel.isVisible)
            #expect(!harness.window.testKey)
            #expect(!harness.fieldHasFocus)
            #expect(try await harness.storedTexts() == [["A synthetic line ended while the panel closes"]])
        }

        @Test func newNoteDuringACloseIsIgnored() async throws {
            let gate = EndGate()
            let harness = PanelHarness { HeldEndEngine(base: $0.engine, gate: gate) }
            defer { harness.tearDown() }
            try await harness.showTyping()
            harness.panel.edit("A synthetic line closed by Esc")
            await harness.model.settle()

            harness.panel.close()
            #expect(!harness.panel.fieldMayTakeFocus)
            let requests = harness.panel.focusRequest
            harness.panel.newNote()
            harness.panel.done()
            #expect(harness.panel.focusRequest == requests)

            await gate.release()
            await harness.model.settle()
            #expect(await FocusProbe.eventually { !harness.panel.isVisible })
            #expect(try await harness.storedTexts() == [["A synthetic line closed by Esc"]])
        }

        @Test func aPassiveRecordingNeverTakesTheFocus() async throws {
            let harness = PanelHarness()
            defer { harness.tearDown() }
            let editing = harness.watchEditing()
            defer { editing.stop() }

            harness.panel.showRecording(held: true, continuing: nil)
            #expect(harness.panel.isVisible)
            #expect(!harness.panel.takesKeyboard)
            harness.model.press(.holdStart)
            await harness.model.settle()
            #expect(await FocusProbe.eventually { harness.model.recording.isRecording })
            harness.model.press(.holdRelease)
            await harness.model.settle()
            #expect(await FocusProbe.eventually { harness.model.recording == .idle })
            await FocusProbe.quiet()

            #expect(!harness.window.testKey)
            #expect(harness.panel.focusRequest == 0)
            #expect(!harness.fieldHasFocus)
            #expect(!editing.happened)
        }

        @Test func keyEquivalentsReachDoneAndNewNote() throws {
            let window = CapturePanelWindow()
            defer { window.close() }
            var done = 0
            var newNote = 0
            var interactions = 0
            window.onDone = { done += 1 }
            window.onNewNote = { newNote += 1 }
            window.onInteraction = { interactions += 1 }

            #expect(window.performKeyEquivalent(with: try Keys.commandN()))
            #expect(window.performKeyEquivalent(with: try Keys.commandN(capsLock: true)))
            #expect(newNote == 2)
            #expect(window.performKeyEquivalent(with: try Keys.commandReturn()))
            #expect(window.performKeyEquivalent(with: try Keys.commandKeypadEnter()))
            #expect(done == 2)
            #expect(interactions == 4)

            let shiftN = try Keys.make("N", flags: [.command, .shift], keyCode: kVK_ANSI_N)
            #expect(!window.performKeyEquivalent(with: shiftN))
            #expect(!window.performKeyEquivalent(with: try Keys.make("n", flags: [], keyCode: kVK_ANSI_N)))
            #expect(newNote == 2)
            #expect(done == 2)
            #expect(interactions == 4)
        }

        /// A key event built in a test always reads lower case, so Caps Lock is checked here.
        @Test func capsLockAndTheKeypadDoNotChangeTheShortcuts() {
            typealias Panel = CapturePanelWindow
            #expect(Panel.shortcut(characters: "n", flags: .command) == .newNote)
            #expect(Panel.shortcut(characters: "N", flags: [.command, .capsLock]) == .newNote)
            #expect(Panel.shortcut(characters: "\r", flags: .command) == .done)
            #expect(Panel.shortcut(characters: "\r", flags: [.command, .capsLock]) == .done)
            #expect(Panel.shortcut(characters: "\u{3}", flags: [.command, .numericPad]) == .done)
            #expect(Panel.shortcut(characters: "N", flags: [.command, .shift]) == nil)
            #expect(Panel.shortcut(characters: "n", flags: [.command, .option]) == nil)
            #expect(Panel.shortcut(characters: "\r", flags: []) == nil)
            #expect(Panel.shortcut(characters: nil, flags: .command) == nil)
        }
    }

    /// A panel over a preview store, in a window that never shows.
    @MainActor
    final class PanelHarness {
        let root = FocusProbe.temporaryRoot("KnotPanelFocus")
        let environment: AppEnvironment
        let model: NoteViewModel
        let window = TestPanelWindow()
        let panel: CapturePanel

        init(engine: ((AppEnvironment) -> any CaptureEngine)? = nil) {
            var environment = AppEnvironment.makePreview(root: root)
            if let engine { environment.engine = engine(environment) }
            self.environment = environment
            model = NoteViewModel(
                environment: environment, context: UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild),
                surface: .macPanel, followsAppendWindow: false, announcer: RecordingAnnouncer())
            panel = CapturePanel(model: model, openMicrophoneSettings: {}, window: window, watchesOutsideClicks: false)
        }

        var field: NSTextField? { FocusProbe.captureField(in: window) }
        var fieldHasFocus: Bool { FocusProbe.hasFocus(field, in: window) }

        /// A tap of the hotkey: the panel takes the keyboard, and the field the focus.
        func showTyping() async throws {
            panel.showTyping()
            await model.settle()
            try #require(await FocusProbe.eventually { self.fieldHasFocus })
        }

        /// Notes each time a text input of the panel takes the focus, whichever field it is.
        func watchEditing() -> EditingWatch { EditingWatch(window) }

        func resignKey() {
            window.testKey = false
            panel.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        }

        func stream() async throws -> [NoteRecord] {
            try await environment.notes.stream(after: nil, limit: 50).notes
        }

        func storedTexts() async throws -> [[String]] {
            try await stream().map { $0.liveSegments.map(\.text) }
        }

        func tearDown() {
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @MainActor
    final class EditingWatch {
        private(set) var happened = false
        private var observation: NSKeyValueObservation?

        init(_ window: NSWindow) {
            observation = window.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
                MainActor.assumeIsolated {
                    if window.firstResponder is NSText || window.firstResponder is NSTextField { self?.happened = true }
                }
            }
        }

        func stop() { observation = nil }
    }

    /// Key events as AppKit builds them, handed to a window's key equivalent method. None is
    /// posted to the system.
    enum Keys {
        static func make(_ characters: String, flags: NSEvent.ModifierFlags, keyCode: Int) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                    keyCode: UInt16(keyCode)))
        }

        static func commandN(capsLock: Bool = false) throws -> NSEvent {
            try make(capsLock ? "N" : "n", flags: capsLock ? [.command, .capsLock] : .command, keyCode: kVK_ANSI_N)
        }

        static func commandReturn() throws -> NSEvent { try make("\r", flags: .command, keyCode: kVK_Return) }

        static func commandKeypadEnter() throws -> NSEvent {
            try make("\u{3}", flags: [.command, .numericPad], keyCode: kVK_ANSI_KeypadEnter)
        }
    }
#endif
