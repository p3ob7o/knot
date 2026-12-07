import Foundation
import KnotCore
import KnotUI
import Testing

#if DEBUG || KNOT_FAKES
    import KnotFakes

    struct MainWindowLifecycleTests {
        @Test
        @MainActor
        func stoppingARecordingWhileTheMainWindowIsClosedResetsOnReopen() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMainLifecycle-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let captureAnnouncer = RecordingAnnouncer()
            let panelAnnouncer = RecordingAnnouncer()
            let capture = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
                announcer: captureAnnouncer)
            let panel = NoteViewModel(
                environment: environment, context: context, surface: .macPanel, followsAppendWindow: false,
                announcer: panelAnnouncer)
            let lifecycle = MainWindowLifecycle(capture: capture) {}
            lifecycle.startObservingCapture()
            defer { lifecycle.stopObserving() }
            let panelObserver = Task {
                await panel.observeRecordings(announceStart: false) { capture.lastLocalRecording != $0 }
            }
            defer { panelObserver.cancel() }
            await Task.yield()

            lifecycle.windowWillShow()
            panel.press(.holdStart)
            await panel.settle()
            #expect(await eventually { capture.recording.isRecording && capture.noteID != nil })
            let recordedNote = try #require(capture.noteID)

            // Main window closes while recording is live; its view disappears, but observation stays.
            lifecycle.windowClosed()
            #expect(capture.recording.isRecording)

            // Stop arrives from the panel while the main window is absent.
            panel.press(.holdRelease)
            await panel.settle()
            #expect(await eventually { capture.recording == .idle })
            #expect(panelAnnouncer.heard == [.recordingStarted, .recordingStopped])
            #expect(captureAnnouncer.heard.isEmpty)

            // Reopening the window resets the finished capture surface to a blank page.
            lifecycle.windowWillShow()
            await capture.settle()
            #expect(capture.noteID == nil)

            capture.fieldChanged("Typed after reopen")
            capture.endCapture()
            await capture.settle()
            let typedNote = try #require(capture.noteID)
            #expect(typedNote != recordedNote)
        }

        @Test
        @MainActor
        func openingTheMainWindowForTheFirstTimeAfterAPanelRecordingStartsBlank() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMainLifecycleFirst-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let captureAnnouncer = RecordingAnnouncer()
            let panelAnnouncer = RecordingAnnouncer()
            let capture = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
                announcer: captureAnnouncer)
            let panel = NoteViewModel(
                environment: environment, context: context, surface: .macPanel, followsAppendWindow: false,
                announcer: panelAnnouncer)
            let lifecycle = MainWindowLifecycle(capture: capture) {}
            lifecycle.startObservingCapture()
            defer { lifecycle.stopObserving() }
            let panelObserver = Task {
                await panel.observeRecordings(announceStart: false) { capture.lastLocalRecording != $0 }
            }
            defer { panelObserver.cancel() }
            await Task.yield()

            // Menu-bar launch: the main window has never been shown when the panel records.
            panel.press(.holdStart)
            await panel.settle()
            #expect(await eventually { capture.recording.isRecording })
            panel.press(.holdRelease)
            await panel.settle()
            #expect(await eventually { capture.recording == .idle })
            let panelNote = try #require(panel.noteID)
            #expect(panelAnnouncer.heard == [.recordingStarted, .recordingStopped])
            #expect(captureAnnouncer.heard.isEmpty)

            // Opening the main window for the first time starts on a blank page.
            lifecycle.windowWillShow()
            await capture.settle()
            #expect(capture.noteID == nil)

            capture.fieldChanged("First main window note")
            capture.endCapture()
            await capture.settle()
            let typedNote = try #require(capture.noteID)
            #expect(typedNote != panelNote)
        }

        @Test
        @MainActor
        func closingAfterConvertingAnOpenedNoteWithNewNoteResetsBackToCapture() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMainLifecycleOpen-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let capture = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
                announcer: RecordingAnnouncer())
            capture.fieldChanged("Stream note")
            capture.endCapture()
            await capture.settle()
            let original = try #require(capture.noteID)

            var openNote: NoteViewModel? = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, opening: original,
                followsAppendWindow: false, announcer: RecordingAnnouncer())
            let lifecycle = MainWindowLifecycle(capture: capture) { openNote = nil }
            lifecycle.startObservingCapture()
            lifecycle.trackOpenNote(openNote)
            defer { lifecycle.stopObserving() }

            openNote?.newNote()
            await openNote?.settle()
            openNote?.fieldChanged("Line in converted capture")
            openNote?.endCapture()
            await openNote?.settle()
            let convertedNote = try #require(openNote?.noteID)
            #expect(convertedNote != original)

            lifecycle.windowClosed()
            #expect(openNote == nil)
            #expect(capture.noteID == nil)

            lifecycle.windowWillShow()
            capture.fieldChanged("Fresh after reopen")
            capture.endCapture()
            await capture.settle()
            let freshNote = try #require(capture.noteID)
            #expect(freshNote != original)
            #expect(freshNote != convertedNote)
        }

        @Test
        @MainActor
        func crossSurfaceStopsAnnounceOnceInBothDirections() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMainLifecycleCross-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let captureAnnouncer = RecordingAnnouncer()
            let panelAnnouncer = RecordingAnnouncer()
            let capture = NoteViewModel(
                environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
                announcer: captureAnnouncer)
            let panel = NoteViewModel(
                environment: environment, context: context, surface: .macPanel, followsAppendWindow: false,
                announcer: panelAnnouncer)
            let lifecycle = MainWindowLifecycle(capture: capture) {}
            lifecycle.startObservingCapture()
            defer { lifecycle.stopObserving() }
            let panelObserver = Task {
                await panel.observeRecordings(announceStart: false) { capture.lastLocalRecording != $0 }
            }
            defer { panelObserver.cancel() }
            await Task.yield()

            // Panel starts, main window stops directly.
            panel.press(.holdStart)
            await panel.settle()
            #expect(await eventually { capture.recording.isRecording })
            capture.press(.holdRelease)
            await capture.settle()
            #expect(await eventually { panel.recording == .idle && capture.recording == .idle })
            #expect(panelAnnouncer.heard == [.recordingStarted, .recordingStopped])
            #expect(captureAnnouncer.heard.isEmpty)

            // Main window starts, panel stops directly.
            capture.press(.holdStart)
            await capture.settle()
            #expect(await eventually { panel.recording.isRecording })
            panel.press(.holdRelease)
            await panel.settle()
            #expect(await eventually { capture.recording == .idle && panel.recording == .idle })
            #expect(captureAnnouncer.heard == [.recordingStarted, .recordingStopped])
            #expect(panelAnnouncer.heard == [.recordingStarted, .recordingStopped])
        }

        @MainActor
        private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }
    }
#endif
