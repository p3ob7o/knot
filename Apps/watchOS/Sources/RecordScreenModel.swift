import Foundation
import KnotCore
import KnotLink
import KnotUI
import Observation

/// What the record screen says under its control. Every outcome of a press has words, and so
/// has a recording that stopped by itself. Nothing implies that Knot is recording until the
/// recording is live (docs/product-spec.md §4.5).
enum RecordStatus: Equatable, Sendable {
    /// Nothing to say: the app has just opened, or a press is starting a recording.
    case ready
    /// The recording is live.
    case recording
    /// The recording stopped at a press, and this became of it.
    case stopped(RecordFate)
    /// A tap-started recording stopped within a second: nothing was kept.
    case tooShort
    /// The recording could not start, for this reason.
    case couldNotStart(RecordFailure)
    /// The recording stopped by itself, for this reason, and this became of it.
    case stoppedEarly(EarlyStop, RecordFate?)
    /// A recording is live, and the one before it stopped by itself, for this reason, and this
    /// became of it.
    case recordingAfterEarlyStop(EarlyStop, RecordFate)

    var primaryText: String? {
        switch self {
        case .ready: nil
        case .recording, .recordingAfterEarlyStop: String(localized: "Recording")
        case .stopped(let fate), .stoppedEarly(_, let fate?): fate.primaryText
        case .tooShort: String(localized: "Too short. Nothing was kept.")
        case .couldNotStart: String(localized: "Couldn’t start.")
        case .stoppedEarly(_, nil): String(localized: "Recording stopped.")
        }
    }

    var detailText: String? {
        switch self {
        case .ready, .recording, .tooShort: nil
        case .stopped(let fate): fate.detailText
        case .couldNotStart(let failure): failure.text
        case .stoppedEarly(let reason, let fate):
            if let detail = fate?.detailText {
                String(localized: "\(reason.text) \(detail)")
            } else {
                reason.text
            }
        case .recordingAfterEarlyStop(let reason, let fate):
            String(localized: "Previous recording: \(reason.text) \(fate.text)")
        }
    }

    var usesOutcomeTitle: Bool {
        switch self {
        case .recording, .recordingAfterEarlyStop, .stopped(.saved), .stoppedEarly(_, .saved?),
            .stoppedEarly(_, nil):
            true
        default:
            false
        }
    }
}

/// What became of a recording that stopped.
enum RecordFate: Equatable, Sendable {
    /// Kept on the Watch, to be sent to the iPhone.
    case saved
    /// Kept on the Watch, but a step failed for good, so it cannot be sent.
    case savedNotSendable
    /// It held no audio, so nothing is kept.
    case nothingRecorded

    init(_ outcome: WatchCoordinator.StopOutcome) {
        switch outcome {
        case .sent, .acknowledged: self = .saved
        case .kept(_, let error): self = error.isFinal ? .savedNotSendable : .saved
        case .endedWithoutAudio: self = .nothingRecorded
        }
    }

    var primaryText: String {
        switch self {
        case .saved: String(localized: "Saved")
        case .savedNotSendable: String(localized: "Saved on this Watch.")
        case .nothingRecorded: String(localized: "Nothing was kept.")
        }
    }

    var detailText: String? {
        self == .savedNotSendable ? String(localized: "It can’t be sent to the iPhone.") : nil
    }

    var text: String {
        guard let detailText else { return primaryText }
        return String(localized: "\(primaryText) \(detailText)")
    }

    /// What VoiceOver says of it.
    var announcement: Announcement { self == .nothingRecorded ? .recordingDiscarded : .recordingStopped }
}

/// Why a recording stopped by itself (docs/product-spec.md §4.2 and §4.4).
enum EarlyStop: Equatable, Sendable {
    case limitReached
    case interrupted
    case inputLost
    case diskFull
    case writeFailed
    case other

    init(_ ending: RecordingEnding) {
        switch ending {
        case .limitReached: self = .limitReached
        case .interrupted: self = .interrupted
        case .inputLost: self = .inputLost
        case .diskFull: self = .diskFull
        case .writeFailed: self = .writeFailed
        case .stopped, .recovered, .discarded: self = .other
        }
    }

    var text: String {
        switch self {
        case .limitReached: String(localized: "Stopped at 30 minutes.")
        case .interrupted: String(localized: "A call or another app took the microphone.")
        case .inputLost: String(localized: "The microphone went away.")
        case .diskFull: String(localized: "This Watch is full.")
        case .writeFailed: String(localized: "It couldn’t be written further.")
        case .other: String(localized: "It ended.")
        }
    }
}

/// Why a recording could not start, in words a person can act on, from the error's next action.
enum RecordFailure: Equatable, Sendable {
    case microphoneRefused
    case noMicrophone
    case microphoneBusy
    case tooLittleSpace
    /// The app could not set itself up to record.
    case notReady
    case other

    init(_ error: KnotError) {
        switch error.next {
        case .allowMicrophone: self = .microphoneRefused
        case .connectMicrophone: self = .noMicrophone
        case .waitAndRetry: self = .microphoneBusy
        case .freeSpace: self = .tooLittleSpace
        default: self = .other
        }
    }

    var text: String {
        switch self {
        case .microphoneRefused: String(localized: "Allow the microphone in Settings.")
        case .noMicrophone: String(localized: "No microphone is available.")
        case .microphoneBusy: String(localized: "The microphone is busy. Try again in a moment.")
        case .tooLittleSpace: String(localized: "There isn’t enough space on this Watch.")
        case .notReady: String(localized: "Knot can’t record on this Watch right now.")
        case .other: String(localized: "Try again.")
        }
    }
}

/// The screen, URL and intents share the same transition guard.
@MainActor
@Observable
final class RecordScreenModel: WatchRecordingControl {
    private(set) var phase: KnotUI.RecordingPhase = .idle
    private(set) var status: RecordStatus = .ready
    private(set) var startedAt: Date?
    private(set) var continuesNote = false
    private(set) var levels: [Float] = []
    private(set) var lowSpace = false

    @ObservationIgnored private let composition: WatchComposition
    @ObservationIgnored private let announcer: any Announcer
    @ObservationIgnored private let publisher: WatchLauncherPublisher?
    @ObservationIgnored private var launched = false
    @ObservationIgnored private var latestSelfStop: CaptureID?
    @ObservationIgnored private var stoppedWhileStarting: Set<CaptureID> = []
    @ObservationIgnored private var awaitingFate: Set<CaptureID> = []
    @ObservationIgnored private var finalBeforeNotice: [CaptureID: WatchCoordinator.RecordingEndedByItself] = [:]
    @ObservationIgnored private var startedBy: Press?
    @ObservationIgnored private let liveStatusTick: @MainActor @Sendable () async throws -> Void
    @ObservationIgnored private var liveStatusTask: Task<Void, Never>?

    #if DEBUG
        private(set) var compositionText: String?
        private(set) var suiteText: String?
        var intentCheckPassed = false
    #endif

    init(
        composition: WatchComposition, announcer: any Announcer = VoiceOverAnnouncer(),
        liveStatusTick: @escaping @MainActor @Sendable () async throws -> Void = {
            try await Task.sleep(for: .seconds(2))
        }
    ) {
        self.composition = composition
        self.announcer = announcer
        self.liveStatusTick = liveStatusTick
        publisher = composition.recordingStateSuite.flatMap(WatchLauncherPublisher.init)
        refreshStorage()
        refreshReport()
        guard let coordinator = composition.coordinator else { return }
        let stops = coordinator.selfStops()
        let endings = coordinator.endings()
        Task { [weak self] in
            for await stop in stops { self?.selfStopped(stop) }
        }
        Task { [weak self] in
            for await ending in endings { self?.ended(ending) }
        }
        if let levels = composition.levels {
            Task { [weak self] in
                for await level in levels { self?.addLevel(level) }
            }
        }
        if let publisher {
            let counts = composition.environment.watchLink.counts()
            Task {
                for await value in counts { publisher.publish(value) }
            }
        }
    }

    deinit { liveStatusTask?.cancel() }

    var controlDisabled: Bool { phase == .starting || phase == .stopping }

    func launch() {
        guard !launched, let coordinator = composition.coordinator else { return }
        launched = true
        Task { await coordinator.launch() }
    }

    func cameForward() {
        refreshStorage()
        let link = composition.environment.watchLink
        Task { await link.resume(.appForeground) }
    }

    func refreshStorage() {
        // Leave room for a full-length working PCM recording on the Watch's volume.
        lowSpace = composition.freeBytes().map { $0 < 180 << 20 } ?? false
    }

    func clearOutcome() async {
        guard composition.clearsOutcomes, phase == .idle, status != .ready else { return }
        if case .stoppedEarly(_, nil) = status { return }
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        guard phase == .idle else { return }
        status = .ready
    }

    func press() {
        let press = Press(.tap, at: composition.pressClock.now())
        Task { _ = try? await perform(.toggle, press: press) }
    }

    func startRecording() async throws(KnotError) -> RecordingPressOutcome {
        try await perform(.start, press: Press(.tap, at: composition.pressClock.now()))
    }

    func stopRecording() async throws(KnotError) -> RecordingPressOutcome {
        try await perform(.stop, press: Press(.tap, at: composition.pressClock.now()))
    }

    private func perform(_ action: PressAction, press: Press) async throws(KnotError) -> RecordingPressOutcome {
        guard !controlDisabled, action != .stop || phase.isRecording else { return .ignored }
        guard let coordinator = composition.coordinator else {
            couldNotStart(.notReady)
            composition.environment.cues.emit(.couldNotStart)
            throw composition.problem ?? .portUnavailable
        }

        if case .recording(let capture) = phase {
            guard action != .start else { return .ignored }
            phase = .stopping
            liveStatusTask?.cancel()
            status = .ready
            startedAt = nil
            let outcome: WatchCoordinator.PressOutcome
            // Decide against the recording the user saw. If it already self-stopped,
            // neither operation can accidentally start a new one.
            if let startedBy, RecordingPressRule.isAccidental(start: startedBy, stop: press) {
                outcome = await coordinator.discard().map { .discarded($0) } ?? .ignored
            } else {
                outcome = await coordinator.stop().map { .stopped($0) } ?? .ignored
            }
            return didStop(outcome, capture: capture)
        }

        phase = .starting
        // Keep the unresolved notice while a new recording starts during conversion.
        switch status {
        case .stoppedEarly(_, nil): break
        default:
            status = .ready
            latestSelfStop = nil
        }
        // From the idle guard above, press runs the coordinator's orphan recovery rule.
        switch await coordinator.press(press) {
        case .started(let capture):
            defer {
                stoppedWhileStarting.removeAll()
                refreshReport()
            }
            if stoppedWhileStarting.contains(capture) {
                phase = .idle
                return .ignored
            }
            // The live recorder can return a session that already began to end, without
            // issuing a live cue. Leave the screen quiet until its self-stop arrives.
            let snapshot = composition.environment.recordingState.read()
            if composition.recordingStateSuite != nil,
                snapshot.phase != .recording || snapshot.captureID != capture
            {
                phase = .idle
                return .ignored
            }
            phase = .recording(capture)
            startedBy = press
            startedAt = snapshot.startedAt ?? press.at
            continuesNote = false
            liveStatusTask = Task { [weak self, liveStatusTick] in
                while await self?.refreshLiveStatus(for: capture) == true {
                    do { try await liveStatusTick() } catch { return }
                }
            }
            levels = []
            if case .stoppedEarly(let reason, let fate?) = status {
                status = .recordingAfterEarlyStop(reason, fate)
            } else {
                status = .recording
            }
            if publisher != nil { WatchLauncherPublisher.reload() }
            announcer.announce(.recordingStarted)
            return .started(state(capture, outcome: .open, liveSince: self.startedAt))
        case .failedToStart(let error):
            couldNotStart(RecordFailure(error))
            throw error
        default:
            phase = .idle
            return .ignored
        }
    }

    /// Refresh while the same capture is live. Late phone context applies to the time
    /// the recording started, even if the current time has moved outside the append window.
    private func refreshLiveStatus(for capture: CaptureID) async -> Bool {
        guard !Task.isCancelled, phase == .recording(capture), let startedAt else { return false }
        refreshStorage()
        let forecast = await composition.forecast(startedAt)
        guard !Task.isCancelled, phase == .recording(capture) else { return false }
        continuesNote = forecast
        return true
    }

    private func didStop(
        _ outcome: WatchCoordinator.PressOutcome, capture: CaptureID
    ) -> RecordingPressOutcome {
        phase = .idle
        defer {
            refreshStorage()
            refreshReport()
        }
        if latestSelfStop == capture { return .ignored }
        switch outcome {
        case .stopped(let stop):
            latestSelfStop = nil
            let fate = RecordFate(stop)
            status = .stopped(fate)
            if fate != .nothingRecorded { composition.environment.cues.emit(.saved) }
            announcer.announce(fate.announcement)
            switch stop {
            case .kept(_, let error):
                return .stopped(state(capture, outcome: error.isFinal ? .failed(error.code) : .stored))
            case .endedWithoutAudio: return .stopped(state(capture, outcome: .discardedEmpty))
            case .sent, .acknowledged: return .stopped(state(capture, outcome: .stored))
            }
        case .discarded:
            latestSelfStop = nil
            status = .tooShort
            composition.environment.cues.emit(.discarded)
            announcer.announce(.recordingDiscarded)
            return .stopped(state(capture, outcome: .discardedEmpty))
        default: return .ignored
        }
    }

    private func state(_ capture: CaptureID, outcome: CaptureOutcome, liveSince: Date? = nil) -> CaptureState {
        // This shared intent result has no Watch path. Its deferred path represents local
        // durability followed by import on the phone.
        CaptureState(
            captureID: capture, kind: .voice, noteID: nil, outcome: outcome,
            path: .inbox(KnotError.storeNotOpen.code), durableRevision: 0, liveSince: liveSince)
    }

    private func couldNotStart(_ reason: RecordFailure) {
        phase = .idle
        latestSelfStop = nil
        status = .couldNotStart(reason)
        refreshStorage()
        refreshReport()
        announcer.announce(.recordingCouldNotStart)
    }

    private func selfStopped(_ stop: WatchCoordinator.SelfStop) {
        latestSelfStop = stop.captureID
        awaitingFate.insert(stop.captureID)
        switch phase {
        case .starting:
            stoppedWhileStarting.insert(stop.captureID)
        case .recording(let capture) where capture == stop.captureID:
            liveStatusTask?.cancel()
            phase = .idle
            startedAt = nil
        default:
            break
        }
        if !phase.isRecording {
            status = .stoppedEarly(EarlyStop(stop.ending), nil)
        }
        refreshStorage()
        refreshReport()
        announcer.announce(.recordingStopped)
        if let final = finalBeforeNotice.removeValue(forKey: stop.captureID) {
            ended(final)
        }
    }

    private func ended(_ ending: WatchCoordinator.RecordingEndedByItself) {
        // The immediate and final streams can be scheduled in either order. The notice
        // names the capture before its eventual outcome can change the screen.
        guard awaitingFate.remove(ending.captureID) != nil else {
            finalBeforeNotice[ending.captureID] = ending
            return
        }
        guard latestSelfStop == ending.captureID else { return }
        let reason = EarlyStop(ending.ending)
        let fate = RecordFate(ending.outcome)
        status = phase.isRecording ? .recordingAfterEarlyStop(reason, fate) : .stoppedEarly(reason, fate)
        refreshReport()
    }

    private func addLevel(_ level: WatchLevel) {
        guard case .recording(let capture) = phase, level.capture == capture else { return }
        if levels.count == 20 { levels.removeFirst() }
        levels.append(level.peak)
    }

    private func refreshReport() {
        #if DEBUG
            compositionText = composition.report?.text
            if composition.report != nil, let suite = composition.recordingStateSuite,
                let defaults = UserDefaults(suiteName: suite)
            {
                let now = Date.now
                if let live = WatchLauncherDefaults.liveRecording(in: defaults, at: now) {
                    let expired = WatchLauncherDefaults.liveRecording(
                        in: defaults, at: live.expiry.addingTimeInterval(2))
                    suiteText = expired == nil ? "Recording suite live, expires" : "Recording suite did not expire"
                } else {
                    suiteText = "Recording suite idle"
                }
            }
        #endif
    }
}
