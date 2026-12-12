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

        @Test func unmountedCaptureFieldDoesNotFocusEditableSegment() async throws {
            let root = FocusProbe.temporaryRoot("KnotDelayedCaptureField")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let model = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
                announcer: RecordingAnnouncer())
            let state = DelayedCaptureState()
            var focusedCount = 0
            let window = TestKeyWindow.hosting(
                DelayedCaptureHost(model: model, state: state) { focusedCount += 1 })
            defer {
                window.contentView = nil
                window.close()
            }

            // While only an editable segment field is mounted, focus stays pending.
            try #require(await FocusProbe.eventually { FocusProbe.fields(in: window).count == 1 })
            let segment = try #require(FocusProbe.fields(in: window).first)
            await FocusProbe.quiet()
            #expect(!FocusProbe.hasFocus(segment, in: window))
            #expect(focusedCount == 0)

            // Once the capture field mounts, it receives focus and onFocused fires.
            state.showsCaptureField = true
            #expect(
                await FocusProbe.eventually {
                    focusedCount == 1 && MacCaptureFocusRequest.captureHasFocus(in: window)
                })
            #expect(!FocusProbe.hasFocus(segment, in: window))
        }

        @Test func newNoteDismissesSearchAndMovesFocusToCaptureField() async throws {
            let root = FocusProbe.temporaryRoot("KnotSearchNewNoteFocus")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let model = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
                announcer: RecordingAnnouncer())
            let state = SearchableDetailState()
            state.searchPresented = true
            let window = TestKeyWindow.hosting(
                SearchableDetailHost(model: model, player: PlayerViewModel(player: environment.player), state: state),
                toolbar: true)
            defer {
                window.contentView = nil
                window.close()
            }

            // Locate the real toolbar NSSearchField created by .searchable(placement: .toolbar).
            func findSearchField() -> NSSearchField? {
                for item in window.toolbar?.items ?? [] {
                    if let searchItem = item as? NSSearchToolbarItem { return searchItem.searchField }
                }
                func walk(_ view: NSView) -> NSSearchField? {
                    if let sf = view as? NSSearchField { return sf }
                    for child in view.subviews {
                        if let sf = walk(child) { return sf }
                    }
                    return nil
                }
                return window.contentView?.superview.flatMap(walk)
            }

            try #require(
                await FocusProbe.eventually {
                    FocusProbe.captureField(in: window) != nil && findSearchField() != nil
                })
            let searchField = try #require(findSearchField())
            try #require(window.makeFirstResponder(searchField))
            try #require(FocusProbe.hasFocus(searchField, in: window))
            await FocusProbe.quiet()
            #expect(FocusProbe.hasFocus(searchField, in: window))
            #expect(!MacCaptureFocusRequest.captureHasFocus(in: window))

            // Explicit ⌘N dismisses search, starts a new note, and requests capture focus.
            state.searchRequested = false
            state.searchPresented = false
            model.newNote()
            state.captureFocusRequest += 1
            await model.settle()

            #expect(await FocusProbe.eventually { MacCaptureFocusRequest.captureHasFocus(in: window) })
            #expect(!state.searchPresented)
            #expect(!FocusProbe.hasFocus(searchField, in: window))
        }

        @Test(arguments: [false, true])
        func noteViewNewNoteButtonDismissesSearchAndMovesFocusToCaptureField(slowSave: Bool) async throws {
            let root = FocusProbe.temporaryRoot("KnotSearchNoteViewNewNote")
            defer { try? FileManager.default.removeItem(at: root) }
            let gate = EndGate()
            var environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let now = environment.clock.now()
            let noteID = try await environment.notes.record(
                NewCapture(
                    id: environment.ids.make(), kind: .typed,
                    origin: CaptureOrigin(source: .device(context.thisDevice), surface: .macWindow),
                    launchID: environment.ids.make(), placement: .newNote, startedAt: now, endedAt: now,
                    body: .text("Existing synthetic note in detail"))
            ).noteID
            if slowSave { environment.engine = HeldEndEngine(base: environment.engine, gate: gate) }
            let model = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: noteID,
                followsAppendWindow: false, announcer: RecordingAnnouncer())
            await model.refresh()
            if slowSave {
                model.fieldChanged("Unsaved synthetic line before NoteView New note")
                await model.settle()
            }
            let state = SearchableDetailState()
            state.searchPresented = true
            let window = TestKeyWindow.hosting(
                SearchableDetailHost(model: model, player: PlayerViewModel(player: environment.player), state: state),
                toolbar: true)
            defer {
                window.contentView = nil
                window.close()
            }

            func findSearchField() -> NSSearchField? {
                for item in window.toolbar?.items ?? [] {
                    if let searchItem = item as? NSSearchToolbarItem { return searchItem.searchField }
                }
                func walk(_ view: NSView) -> NSSearchField? {
                    if let sf = view as? NSSearchField { return sf }
                    for child in view.subviews {
                        if let sf = walk(child) { return sf }
                    }
                    return nil
                }
                return window.contentView?.superview.flatMap(walk)
            }

            try #require(
                await FocusProbe.eventually {
                    FocusProbe.captureField(in: window) != nil && findSearchField() != nil
                })
            let searchField = try #require(findSearchField())
            try #require(window.makeFirstResponder(searchField))
            try #require(FocusProbe.hasFocus(searchField, in: window))

            // Simulate NoteView's own New note button / ⌘N shortcut calling model.newNote() directly
            // without touching Search state from the test.
            model.newNote()
            if slowSave {
                #expect(await FocusProbe.eventually { !model.fieldAcceptsTyping })
                await gate.release()
            }
            await model.settle()

            #expect(await FocusProbe.eventually { !state.searchPresented })
            #expect(await FocusProbe.eventually { MacCaptureFocusRequest.captureHasFocus(in: window) })
            #expect(!FocusProbe.hasFocus(searchField, in: window))
        }

        @Test
        func staleAccessibilityFrameOverTitleNeverStealsFocusFromCaptureField() async throws {
            let window = TestKeyWindow(
                contentRect: NSRect(x: 100, y: 100, width: 480, height: 320),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
            window.contentView = container
            defer {
                window.contentView = nil
                window.close()
            }

            let titleField = NSTextField(frame: NSRect(x: 20, y: 220, width: 320, height: 24))
            titleField.isEditable = true
            titleField.placeholderString = "Title"
            titleField.setAccessibilityLabel("Title")

            // A stale accessibility element overlapping Title's exact rect, as happens during a
            // .capture -> .note switch before segments push Capture field down.
            let staleAX = NSView(frame: titleField.frame)
            staleAX.setAccessibilityElement(true)
            staleAX.setAccessibilityLabel("Capture field")

            let captureField = NSTextField(frame: NSRect(x: 20, y: 80, width: 320, height: 24))
            captureField.isEditable = true
            captureField.placeholderString = "Type a thought"
            captureField.setAccessibilityLabel("Capture field")

            // 1. With only Title and the stale AX proxy present, FocusRequestView refuses Title
            // and keeps wantsFocus pending; captureHasFocus rejects Title even if focused.
            container.addSubview(staleAX)
            container.addSubview(titleField)
            let requester = MacCaptureFocusRequest.FocusRequestView(
                fieldReady: true, allowed: true, request: 0, focusOnAppear: true, requireKeyWindow: false)
            requester.frame = container.bounds
            var focusedCount = 0
            requester.onFocused = { focusedCount += 1 }
            container.addSubview(requester)

            try await Task.sleep(for: .milliseconds(80))
            #expect(!FocusProbe.hasFocus(titleField, in: window))
            #expect(requester.wantsFocus)
            #expect(focusedCount == 0)

            try #require(window.makeFirstResponder(titleField))
            try #require(FocusProbe.hasFocus(titleField, in: window))
            #expect(!MacCaptureFocusRequest.captureHasFocus(in: window))

            // 2. Once Capture field mounts elsewhere in the same column, direct identity wins over
            // the stale AX rect and moves focus from Title to Capture field.
            container.addSubview(captureField)
            requester.update(fieldReady: true, allowed: true, request: 1, requireKeyWindow: false)
            #expect(await FocusProbe.eventually { FocusProbe.hasFocus(captureField, in: window) })
            #expect(!FocusProbe.hasFocus(titleField, in: window))
            #expect(MacCaptureFocusRequest.captureHasFocus(in: window))
            #expect(focusedCount == 1)
        }

        @Test
        func isNonCaptureInputDistinguishesNamedEditorsFromCaptureAndUnlabeledInputs() {
            let title = NSTextField()
            title.setAccessibilityLabel("Title")
            #expect(MacCaptureFocusRequest.isNonCaptureInput(title))

            let segment = NSTextField()
            segment.placeholderString = "Text"
            #expect(MacCaptureFocusRequest.isNonCaptureInput(segment))

            let byLabel = NSTextField()
            byLabel.setAccessibilityLabel("Capture field")
            #expect(!MacCaptureFocusRequest.isNonCaptureInput(byLabel))

            let byPlaceholder = NSTextField()
            byPlaceholder.placeholderString = "Type a thought"
            #expect(!MacCaptureFocusRequest.isNonCaptureInput(byPlaceholder))

            let unlabeled = NSTextField()
            #expect(!MacCaptureFocusRequest.isNonCaptureInput(unlabeled))
        }
    }

    @MainActor
    @Observable
    private final class DelayedCaptureState {
        var showsCaptureField = false
    }

    private struct DelayedCaptureHost: View {
        let model: NoteViewModel
        let state: DelayedCaptureState
        let onFocused: () -> Void
        @State private var segmentText = "Existing synthetic segment"
        @FocusState private var fieldFocused: Bool

        var body: some View {
            VStack(alignment: .leading) {
                TextField(text: $segmentText, axis: .vertical) { Text("Text") }
                    .textFieldStyle(.plain)
                if state.showsCaptureField {
                    CaptureField(
                        text: model.fieldText, acceptsTyping: model.fieldAcceptsTyping, isFocused: $fieldFocused,
                        onChange: model.fieldChanged, onSubmit: model.endCapture)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                MacCaptureFocusRequest(fieldReady: model.fieldAcceptsTyping, onFocused: onFocused)
            }
        }
    }

    @MainActor
    @Observable
    private final class SearchableDetailState {
        var query = ""
        var searchRequested = false
        var searchPresented = false
        var captureFocusRequest = 0
    }

    private struct SearchableDetailHost: View {
        let model: NoteViewModel
        let player: PlayerViewModel
        @Bindable var state: SearchableDetailState
        @FocusState private var searchFocused: Bool

        var body: some View {
            NavigationSplitView {
                Text("Sidebar")
            } detail: {
                NoteView(model: model, player: player, observesRecordings: false)
                    .background {
                        MacCaptureFocusRequest(
                            fieldReady: model.fieldAcceptsTyping,
                            allowed: !state.searchPresented && !state.searchRequested,
                            request: state.captureFocusRequest)
                    }
                    .onChange(of: model.isNewNote) { wasNew, isNew in
                        if !wasNew, isNew {
                            state.searchRequested = false
                            state.searchPresented = false
                            state.captureFocusRequest += 1
                        }
                    }
            }
            .searchable(text: $state.query, isPresented: $state.searchPresented, placement: .toolbar, prompt: "Search")
            .searchFocused($searchFocused)
            .onChange(of: state.searchPresented) { _, presented in
                if !presented { searchFocused = false }
            }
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
