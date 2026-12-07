import Foundation
import KnotCore
import KnotUI
import Testing

#if DEBUG || KNOT_FAKES
    import KnotFakes

    private struct FakeClock {
        var now = ContinuousClock.now
        mutating func advance(_ duration: Duration) { now += duration }
    }

    @MainActor
    private final class RecordingPanel: MacCapturePanel {
        let model: NoteViewModel
        let finished: CaptureState? = nil
        let isVisible = false
        var held = false
        var needsHotkey = false
        var externalProblem: SurfaceProblem?
        var stopOrStart: (() -> Void)?
        private(set) var typing: [PanelPresentation] = []
        private(set) var recording: [PanelPresentation] = []
        private(set) var continuing: [Bool?] = []

        init(environment: AppEnvironment) {
            model = NoteViewModel(
                environment: environment,
                context: UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild),
                surface: .macPanel, followsAppendWindow: false, announcer: RecordingAnnouncer())
        }

        func toggleTyping(_ presentation: PanelPresentation) {
            typing.append(presentation)
        }

        func showRecording(held: Bool, continuing: Bool?, presentation: PanelPresentation) {
            self.held = held
            recording.append(presentation)
            self.continuing.append(continuing)
        }

        func decidedDestination(_ continues: Bool) {}
        func setRecordingLive(_ live: Bool) {}
        func ended(_ state: CaptureState) {}
        func updateOutcome(_ record: NoteRecord, for capture: CaptureID) {}
    }

    struct HotkeyGestureTests {
        @Test("panel-tap-takes-the-keyboard")
        @MainActor
        func tapTakesKeyboard() async {
            var clock = FakeClock()
            var gesture = HotkeyGesture()
            #expect(gesture.receive(.keyDown(at: clock.now)) == [.prepareMicrophone])
            clock.advance(.milliseconds(249))
            let effects = gesture.release(at: clock.now)
            #expect(effects == [.releaseMicrophone, .tap])
            await withCoordinator { coordinator, panel in
                coordinator.apply(effects)
                #expect(panel.typing.map(\.takesKeyboard) == [true])
                #expect(panel.recording.isEmpty)
            }
            #expect(gesture.state == .idle)
        }

        @Test("panel-hold-does-not-take-keyboard")
        @MainActor
        func holdKeepsKeyboardInForegroundApp() async {
            var clock = FakeClock()
            var gesture = HotkeyGesture()
            let down = clock.now
            _ = gesture.receive(.keyDown(at: down))
            clock.advance(.milliseconds(250))
            let effects = gesture.receive(.markReached(forKeyDownAt: down))
            #expect(effects == [.startHoldRecording])
            await withCoordinator { coordinator, panel in
                coordinator.apply(effects)
                #expect(panel.typing.isEmpty)
                #expect(panel.recording.map(\.takesKeyboard) == [false])
            }
            #expect(gesture.release(at: clock.now) == [.stopRecording])
        }

        /// A hidden panel's model can hold the note of a recording made in the main window.
        @Test
        @MainActor
        func aHoldWithThePanelHiddenStartsANewNote() async {
            await withCoordinator { coordinator, panel in
                panel.model.fieldChanged("An earlier synthetic line")
                panel.model.endCapture()
                await panel.model.settle()
                let earlier = panel.model.noteID
                #expect(earlier != nil)

                coordinator.start(held: true)
                await panel.model.settle()
                #expect(panel.continuing == [false])
                #expect(panel.model.recording.isRecording)
                #expect(panel.model.noteID != nil)
                #expect(panel.model.noteID != earlier)
            }
        }

        @MainActor
        private func withCoordinator(_ check: (MacCaptureCoordinator, RecordingPanel) async -> Void) async {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacRules-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let panel = RecordingPanel(environment: environment)
            let coordinator = MacCaptureCoordinator(panel: panel, environment: environment, onboardingDefaults: nil)
            await check(coordinator, panel)
            await coordinator.stopAndSettle()
            coordinator.shutDown()
        }

        @Test
        func releaseBeatsTheDeadline() {
            var clock = FakeClock()
            var gesture = HotkeyGesture()
            let down = clock.now
            _ = gesture.receive(.keyDown(at: down))
            clock.advance(.milliseconds(250))
            #expect(gesture.release(at: clock.now) == [.startHoldRecording, .stopRecording])
            #expect(gesture.receive(.markReached(forKeyDownAt: down)).isEmpty)
        }

        @Test("hotkey-release-that-never-arrives")
        func missingRelease() {
            let down = FakeClock().now
            var gesture = HotkeyGesture()
            _ = gesture.receive(.keyDown(at: down))
            _ = gesture.receive(.markReached(forKeyDownAt: down))
            var escape = gesture
            var nextPress = gesture
            var stopButton = gesture
            #expect(escape.receive(.escape) == [.stopRecording])
            #expect(nextPress.receive(.keyDown(at: down + .seconds(1))) == [.stopRecording])
            #expect(stopButton.receive(.escape) == [.stopRecording])
            #expect(gesture.checkModifiers(required: [], held: []).isEmpty)
            #expect(gesture.checkModifiers(required: [.command, .shift], held: [.command, .shift, .control]).isEmpty)
            #expect(gesture.checkModifiers(required: [.command, .shift], held: .command) == [.stopRecording])
        }

        @Test(arguments: [Duration.milliseconds(249), .milliseconds(250)])
        @MainActor
        func preparationReleasesOnlyOnTap(_ elapsed: Duration) async throws {
            let locations = try StoreLocations.resolve(
                flavour: .dev, platform: .macOS, appContainer: FileManager.default.temporaryDirectory,
                appGroup: .absent, devStoreFolder: UUID().uuidString, environment: [:])
            let recorder = ScriptedRecorder(locations: locations, layer: PosixFileLayer(), clock: SystemWallClock())
            var preparation = HotkeyPreparation(recorder: recorder)
            var gesture = HotkeyGesture()
            let down = FakeClock().now
            for effect in gesture.receive(.keyDown(at: down)) { preparation.apply(effect) }
            for effect in gesture.release(at: down + elapsed) { preparation.apply(effect) }
            await preparation.pending?.value
            #expect(recorder.prepareCount == 1)
            #expect(recorder.releasePreparationCount == (elapsed < HotkeyMachine.holdMark ? 1 : 0))
        }

        @Test
        func onlyAnUntouchedRecordingPanelHides() {
            var panel = PanelDismissal()
            panel.show(.recording)
            #expect(panel.canAutoHide)
            panel.interacted()
            #expect(!panel.canAutoHide)
            panel.show(.typing)
            #expect(!panel.canAutoHide)
        }

        @Test
        @MainActor
        func panelStopDuringStartStopsOnceReadyAndExternalCueStaysDisabledBeforeAdoption() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotMacCoord-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            var environment = AppEnvironment.makePreview(root: root)
            let captureID: CaptureID = environment.ids.make()
            let engine = GatedRecordingEngine(captureID: captureID, liveSince: environment.clock.now())
            environment.engine = engine
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let panelModel = NoteViewModel(
                environment: environment, context: context, surface: .macPanel, followsAppendWindow: false,
                announcer: RecordingAnnouncer())
            let panel = StubCapturePanel(model: panelModel)
            let coordinator = MacCaptureCoordinator(panel: panel, environment: environment, onboardingDefaults: nil)

            // External live cue before the panel adopts any recording keeps the button disabled (.starting).
            coordinator.cue(.recordingLive)
            #expect(coordinator.panelRecordingPhase == .starting)
            coordinator.cue(.saved)
            #expect(coordinator.panelRecordingPhase == .idle)

            // Local start: once the first-buffer cue arrives, clicking Stop transitions to .stopping
            // and stops the recording as soon as start settles instead of dropping the click.
            coordinator.start(held: false)
            var started = engine.startEntered.makeAsyncIterator()
            _ = await started.next()
            coordinator.cue(.recordingLive)
            #expect(coordinator.panelRecordingPhase.isRecording)

            coordinator.stop()
            #expect(coordinator.panelRecordingPhase == .stopping)
            await engine.releaseStart()
            var stopped = engine.stopEntered.makeAsyncIterator()
            _ = await stopped.next()
            await panelModel.settle()
            #expect(await engine.stopCount == 1)
            #expect(panelModel.recording == .idle)
        }
    }

    @MainActor
    private final class StubCapturePanel: MacCapturePanel {
        let model: NoteViewModel
        var held = false
        var finished: CaptureState?
        var isVisible = true
        var needsHotkey = false
        var externalProblem: SurfaceProblem?
        var stopOrStart: (() -> Void)?

        init(model: NoteViewModel) { self.model = model }
        func toggleTyping(_ presentation: PanelPresentation) {}
        func showRecording(held: Bool, continuing: Bool?, presentation: PanelPresentation) { self.held = held }
        func decidedDestination(_ continues: Bool) {}
        func setRecordingLive(_ live: Bool) {}
        func ended(_ state: CaptureState) { finished = state }
        func updateOutcome(_ record: NoteRecord, for capture: CaptureID) {}
    }

    private actor GatedRecordingEngine: CaptureEngine {
        let captureID: CaptureID
        let liveSince: Date
        private let startEnteredCont: AsyncStream<Void>.Continuation
        nonisolated let startEntered: AsyncStream<Void>
        private let stopEnteredCont: AsyncStream<Void>.Continuation
        nonisolated let stopEntered: AsyncStream<Void>
        private var startGate: CheckedContinuation<Void, Never>?
        private var startReleased = false
        private(set) var stopCount = 0

        init(captureID: CaptureID, liveSince: Date) {
            self.captureID = captureID
            self.liveSince = liveSince
            (startEntered, startEnteredCont) = AsyncStream<Void>.makeStream()
            (stopEntered, stopEnteredCont) = AsyncStream<Void>.makeStream()
        }

        func releaseStart() {
            startReleased = true
            if let startGate {
                self.startGate = nil
                startGate.resume()
            }
        }

        nonisolated func states() -> AsyncStream<CaptureState> { AsyncStream { $0.finish() } }
        func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState { throw .portUnavailable }
        func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState {
            throw .portUnavailable
        }
        func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw .portUnavailable }
        func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw .portUnavailable }
        func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
            -> RecordingPressOutcome
        {
            if stopCount == 0, !startReleased, startGate == nil {
                startEnteredCont.yield(())
                startEnteredCont.finish()
                await withCheckedContinuation { startGate = $0 }
                return .started(
                    CaptureState(
                        captureID: captureID, kind: .voice, noteID: nil, outcome: .open, path: .store,
                        durableRevision: 1, liveSince: liveSince))
            }
            stopCount += 1
            stopEnteredCont.yield(())
            stopEnteredCont.finish()
            return .stopped(
                CaptureState(
                    captureID: captureID, kind: .voice, noteID: nil, outcome: .stored, path: .store,
                    durableRevision: 2))
        }
    }
#endif
