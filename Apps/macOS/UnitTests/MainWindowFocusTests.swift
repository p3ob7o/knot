import AppKit
import Foundation
import KnotCore
import KnotUI
import Observation
import SwiftUI
import Testing

#if DEBUG || KNOT_FAKES
    import KnotFakes

    /// The main window's capture field keeps the keyboard focus across Done and New note, from
    /// the menu or from the note's own buttons, and never takes it from another control. The
    /// detail column is built as `MainWindow` builds it: the note view with the focus request
    /// behind it.
    @MainActor
    @Suite(.serialized)
    struct MainWindowFocusTests {
        @Test func doneGivesTheFocusBackOnceTheEndAnswers() async throws {
            let gate = EndGate()
            let harness = try await DetailHarness.make { HeldEndEngine(base: $0.engine, gate: gate) }
            defer { harness.tearDown() }
            try #require(await FocusProbe.eventually { harness.captureHasFocus })
            harness.model.fieldChanged("A synthetic line finished with Done")
            await harness.model.settle()

            // ⌘↩ in the main window, or its Done button.
            harness.model.endCapture()
            #expect(await FocusProbe.eventually { !harness.captureHasFocus })
            await gate.release()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.captureHasFocus })
            #expect(harness.model.fieldText.isEmpty)
        }

        @Test func theNoteViewsNewNoteGivesTheFocusBack() async throws {
            let gate = EndGate()
            let harness = try await DetailHarness.make { HeldEndEngine(base: $0.engine, gate: gate) }
            defer { harness.tearDown() }
            try #require(await FocusProbe.eventually { harness.captureHasFocus })
            harness.model.fieldChanged("A synthetic line before New note")
            await harness.model.settle()

            // The note view's own New note button calls the model alone.
            harness.model.newNote()
            #expect(await FocusProbe.eventually { !harness.captureHasFocus })
            await gate.release()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.captureHasFocus })
            #expect(harness.model.isNewNote)
        }

        @Test func aQuickEndKeepsTheFocus() async throws {
            let harness = try await DetailHarness.make()
            defer { harness.tearDown() }
            try #require(await FocusProbe.eventually { harness.captureHasFocus })

            harness.model.fieldChanged("A synthetic line saved at once")
            harness.model.endCapture()
            await harness.model.settle()
            #expect(await FocusProbe.eventually { harness.captureHasFocus })

            harness.model.fieldChanged("A second synthetic line")
            harness.model.newNote()
            harness.token.value += 1
            await harness.model.settle()
            #expect(await FocusProbe.eventually { harness.captureHasFocus })
        }

        /// The person was editing the title when Knot left the front (`Shell.leave()`), which
        /// ends the field's typed capture: the title keeps the focus.
        @Test func theTitleKeepsTheFocusWhenTheCaptureEnds() async throws {
            let gate = EndGate()
            let harness = try await DetailHarness.make(opening: "A synthetic open note") {
                HeldEndEngine(base: $0.engine, gate: gate)
            }
            defer { harness.tearDown() }
            try #require(await FocusProbe.eventually { harness.captureHasFocus })
            harness.model.fieldChanged("A synthetic draft below the note")
            await harness.model.settle()
            let title = try #require(FocusProbe.fields(in: harness.window).first)
            try #require(title !== harness.capture)
            try #require(harness.window.makeFirstResponder(title))
            try #require(FocusProbe.hasFocus(title, in: harness.window))

            harness.model.endCapture()
            #expect(await FocusProbe.eventually { !harness.model.fieldAcceptsTyping })
            await gate.release()
            await harness.model.settle()
            await FocusProbe.quiet()

            #expect(FocusProbe.hasFocus(title, in: harness.window))
            #expect(!harness.captureHasFocus)
        }

        @Test func aControlFocusedWhileTheEndRunsKeepsTheFocus() async throws {
            let gate = EndGate()
            let harness = try await DetailHarness.make(opening: "A synthetic open note") {
                HeldEndEngine(base: $0.engine, gate: gate)
            }
            defer { harness.tearDown() }
            try #require(await FocusProbe.eventually { harness.captureHasFocus })
            harness.model.fieldChanged("A synthetic draft below the note")
            await harness.model.settle()

            harness.model.endCapture()
            #expect(await FocusProbe.eventually { !harness.captureHasFocus })
            // A click in the title while the end runs.
            let title = try #require(FocusProbe.fields(in: harness.window).first)
            try #require(harness.window.makeFirstResponder(title))
            await gate.release()
            await harness.model.settle()
            await FocusProbe.quiet()

            #expect(FocusProbe.hasFocus(title, in: harness.window))
        }

        /// ⌘N from the menu (`Shell.newNote()`) while the title is being edited: the note
        /// becomes a new capture, and the field takes the focus.
        @Test func newNoteFromTheMenuMovesTheFocusToTheField() async throws {
            let gate = EndGate()
            let harness = try await DetailHarness.make(opening: "A synthetic open note") {
                HeldEndEngine(base: $0.engine, gate: gate)
            }
            defer { harness.tearDown() }
            try #require(await FocusProbe.eventually { harness.captureHasFocus })
            harness.model.fieldChanged("A synthetic draft below the note")
            await harness.model.settle()
            let title = try #require(FocusProbe.fields(in: harness.window).first)
            try #require(harness.window.makeFirstResponder(title))

            harness.model.newNote()
            harness.token.value += 1
            await gate.release()
            await harness.model.settle()

            #expect(await FocusProbe.eventually { harness.model.mode == .capture && harness.captureHasFocus })
        }

        /// A request that requires the key window waits for it: the panel's field never takes
        /// the focus while the panel does not have the keyboard.
        @Test func aRequestForTheKeyWindowWaitsUntilTheWindowIsKey() async throws {
            let harness = try await DetailHarness.make(field: true)
            defer { harness.tearDown() }
            await FocusProbe.quiet()
            #expect(!harness.captureHasFocus)

            harness.window.testKey = true
            #expect(await FocusProbe.eventually { harness.captureHasFocus })
        }
    }

    @MainActor
    @Observable
    final class FocusToken {
        var value = 0
    }

    /// The detail column as `MainWindow` builds it, over a preview store, in a window that is
    /// never key and never shows.
    @MainActor
    final class DetailHarness {
        let root: URL
        let environment: AppEnvironment
        let model: NoteViewModel
        let token = FocusToken()
        let window: TestKeyWindow

        private init(root: URL, environment: AppEnvironment, model: NoteViewModel, field: Bool) {
            self.root = root
            self.environment = environment
            self.model = model
            if field {
                window = .hosting(KeyWindowField(model: model, token: token))
            } else {
                let player = PlayerViewModel(player: environment.player)
                window = .hosting(Detail(model: model, player: player, token: token))
            }
        }

        /// `opening` records a note with that text and opens it, as the stream does. `field`
        /// shows the capture field alone, behind a request that requires the key window.
        static func make(
            opening text: String? = nil, field: Bool = false, engine: ((AppEnvironment) -> any CaptureEngine)? = nil
        ) async throws -> DetailHarness {
            let root = FocusProbe.temporaryRoot("KnotMainFocus")
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            var note: NoteID?
            if let text {
                let now = environment.clock.now()
                note = try await environment.notes.record(
                    NewCapture(
                        id: environment.ids.make(), kind: .typed,
                        origin: CaptureOrigin(source: .device(context.thisDevice), surface: .macWindow),
                        launchID: environment.ids.make(), placement: .newNote, startedAt: now, endedAt: now,
                        body: .text(text))
                ).noteID
            }
            if let engine { environment.engine = engine(environment) }
            let model = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: note,
                followsAppendWindow: false, announcer: RecordingAnnouncer())
            await model.refresh()
            return DetailHarness(root: root, environment: environment, model: model, field: field)
        }

        var capture: NSTextField? { FocusProbe.captureField(in: window) }
        var captureHasFocus: Bool { FocusProbe.hasFocus(capture, in: window) }

        func tearDown() {
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: root)
        }

        private struct Detail: View {
            let model: NoteViewModel
            let player: PlayerViewModel
            let token: FocusToken

            var body: some View {
                NoteView(model: model, player: player, observesRecordings: false)
                    .background { MacCaptureFocusRequest(model: model, request: token.value) }
            }
        }

        private struct KeyWindowField: View {
            let model: NoteViewModel
            let token: FocusToken
            @FocusState private var focused: Bool

            var body: some View {
                CaptureField(
                    text: model.fieldText, acceptsTyping: model.fieldAcceptsTyping, isFocused: $focused,
                    onChange: model.fieldChanged, onSubmit: model.endCapture
                )
                .padding()
                .background {
                    MacCaptureFocusRequest(
                        fieldReady: model.fieldAcceptsTyping, request: token.value, requireKeyWindow: true)
                }
            }
        }
    }
#endif
