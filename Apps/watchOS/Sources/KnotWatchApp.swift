import KnotCore
import KnotIntents
import KnotUI
import SwiftUI
import WatchKit

@main
struct KnotWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: RecordScreenModel
    @State private var pendingURLStart = false

    private let link: any WatchLink
    private let recordingControl: ForegroundWatchRecording
    private let recordURL = WatchLauncherDefaults.recordingURL(
        scheme: Bundle.main.object(forInfoDictionaryKey: "KnotURLScheme") as? String)

    init() {
        let composition = WatchComposition.make(.current)
        let model = RecordScreenModel(composition: composition)
        _model = State(initialValue: model)
        link = composition.environment.watchLink
        recordingControl = ForegroundWatchRecording(model: model)
        var environment = composition.environment
        environment.watchRecording = recordingControl
        _ = KnotIntentsLive.wire(environment)
    }

    var body: some Scene {
        WindowGroup {
            RecordScreen(model: model)
                .onOpenURL(perform: openRecordingURL)
                .onChange(of: scenePhase, initial: true) {
                    if scenePhase == .active {
                        model.cameForward()
                        startFromURLIfActive()
                    }
                }
                .task {
                    model.launch()
                    #if DEBUG
                        if case .preview(let preview) = WatchLaunch.current {
                            switch preview.scenario {
                            case .appendForecast:
                                if let recordURL { openRecordingURL(recordURL) }
                            case .directionalIntents:
                                await checkDirectionalIntents()
                            default:
                                break
                            }
                        }
                    #endif
                }
        }
        .backgroundTask(.watchConnectivity) { [link] in
            _ = await link.runBackgroundTask(limit: .seconds(15))
        }
    }

    private func openRecordingURL(_ url: URL) {
        guard url == recordURL else { return }
        pendingURLStart = true
        startFromURLIfActive()
    }

    private func startFromURLIfActive() {
        guard pendingURLStart, scenePhase == .active else { return }
        pendingURLStart = false
        Task { _ = try? await model.startRecording() }
    }

    #if DEBUG
        private func checkDirectionalIntents() async {
            do {
                guard case .started = try await recordingControl.startRecording(),
                    try await recordingControl.startRecording() == .ignored,
                    model.phase.isRecording,
                    case .stopped = try await recordingControl.stopRecording(),
                    try await recordingControl.stopRecording() == .ignored
                else { return }
                model.intentCheckPassed = model.status == .stopped(.saved)
            } catch {
                model.intentCheckPassed = false
            }
        }
    #endif
}

/// Foreground App Intents can arrive on a cold launch before WatchKit makes the app active.
private struct ForegroundWatchRecording: WatchRecordingControl {
    let model: RecordScreenModel

    @MainActor
    func startRecording() async throws(KnotError) -> RecordingPressOutcome {
        for _ in 0..<100 {
            guard !Task.isCancelled else { return .ignored }
            if WKApplication.shared().applicationState == .active {
                return try await model.startRecording()
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        throw .appNotInForeground
    }

    func stopRecording() async throws(KnotError) -> RecordingPressOutcome {
        try await model.stopRecording()
    }
}

/// The Watch's one screen.
struct RecordScreen: View {
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.knotTheme) private var theme
    let model: RecordScreenModel

    var body: some View {
        // On the smaller watches the outcome and accessibility text can wrap.
        GeometryReader { geometry in
            ScrollView {
                content.frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .task(id: model.status) { await model.clearOutcome() }
    }

    private var content: some View {
        VStack(spacing: theme.spacing.space1) {
            if let startedAt = model.startedAt {
                HStack(spacing: theme.spacing.space2) {
                    Text(timerInterval: startedAt...Date.distantFuture, countsDown: false, showsHours: false)
                        .font(theme.type[.recordingTime].monospacedDigit())
                        .accessibilityIdentifier("knot.timer")
                    if !dimmed {
                        WaveformView(levels: reduceMotion ? Array(model.levels.suffix(1)) : model.levels)
                            .frame(width: 40, height: 12)
                    }
                }
            }
            recordButton
            if let text = model.status.primaryText {
                Text(text)
                    .font(theme.type[model.status.usesOutcomeTitle ? .outcomeTitle : .outcomeBody])
                    .accessibilityIdentifier("knot.status")
            }
            if let text = model.status.detailText {
                Text(text)
                    .font(theme.type[.outcomeDetail])
                    .foregroundStyle(theme.colors[.textSecondary])
                    .accessibilityIdentifier("knot.status.detail")
            }
            if model.phase.isRecording {
                Text(model.continuesNote ? "Continues a note" : "Starts a new note")
                    .font(theme.type[.outcomeDetail])
                    .foregroundStyle(theme.colors[.textSecondary])
                    .accessibilityIdentifier("knot.placement")
            }
            if model.lowSpace {
                Label {
                    Text("Watch storage nearly full")
                        .foregroundStyle(theme.colors[.textSecondary])
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(theme.colors[.attention])
                }
                .font(theme.type[.outcomeDetail])
                .accessibilityIdentifier("knot.storage")
            }

            #if DEBUG
                if let report = model.compositionText {
                    Text(report).font(theme.type[.outcomeDetail]).accessibilityIdentifier("knot.composition")
                }
                if let report = model.suiteText {
                    Text(report).font(theme.type[.outcomeDetail]).accessibilityIdentifier("knot.recording-suite")
                }
                if model.intentCheckPassed {
                    Text("Directional recording passed").font(theme.type[.outcomeDetail])
                }
            #endif
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, theme.spacing.space1)
    }

    private var recordButton: some View {
        styledButton
            .buttonBorderShape(.circle)
            .buttonSizing(.flexible)
            .frame(width: theme.sizes.recordControlWatch, height: theme.sizes.recordControlWatch)
            .disabled(model.controlDisabled)
            .handGestureShortcut(.primaryAction, isEnabled: !model.controlDisabled)
            .animation(theme.motion.animation(for: .recordingPhase, reduceMotion: reduceMotion), value: model.phase)
            .accessibilityLabel(recordLabel)
            .accessibilityAddTraits(model.phase == .idle ? .startsMediaSession : [])
            .accessibilityIdentifier("knot.record")
    }

    @ViewBuilder private var styledButton: some View {
        if usesRecordingTint {
            button.buttonStyle(.glassProminent).tint(theme.colors[.recording])
        } else {
            button.buttonStyle(.glass)
        }
    }

    private var button: some View {
        Button(action: model.press) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(theme.colors[glyphColor])
                .opacity(model.phase == .stopping ? 0.5 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var usesRecordingTint: Bool {
        !dimmed && (model.phase.isRecording || model.phase == .stopping)
    }

    private var glyphColor: ColorRole {
        if usesRecordingTint { return .onRecord }
        return symbol == "mic.slash" ? .textSecondary : .textPrimary
    }

    private var symbol: String {
        switch model.phase {
        case .recording, .stopping: "stop.fill"
        case .starting: "mic.fill"
        case .idle:
            switch model.status {
            case .stopped(.saved), .stoppedEarly(_, .saved?): "checkmark"
            case .couldNotStart: "mic.slash"
            default: "mic"
            }
        }
    }

    private var recordLabel: Text {
        switch model.phase {
        case .recording: Text("Stop recording")
        case .stopping: Text("Saving recording")
        case .starting: Text("Starting recording")
        case .idle: symbol == "checkmark" ? Text("Saved") : Text("Record")
        }
    }
}
