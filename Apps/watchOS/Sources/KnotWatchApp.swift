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
        VStack(spacing: 4) {
            if let startedAt = model.startedAt {
                HStack(spacing: 8) {
                    Text(timerInterval: startedAt...Date.distantFuture, countsDown: false, showsHours: false)
                        .font(.title3.monospacedDigit())
                        .accessibilityIdentifier("knot.timer")
                    if !dimmed {
                        WaveformView(levels: reduceMotion ? Array(model.levels.suffix(1)) : model.levels)
                            .frame(width: 40, height: 12)
                    }
                }
            }
            recordButton
            if let text = model.status.text {
                Text(text)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("knot.status")
            }
            if model.phase.isRecording {
                Text(model.continuesNote ? "Continues a note" : "Starts a new note")
                    .font(.caption2)
                    .accessibilityIdentifier("knot.placement")
            }
            if model.lowSpace {
                Label("Watch storage nearly full", systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .accessibilityIdentifier("knot.storage")
            }

            #if DEBUG
                if let report = model.compositionText {
                    Text(report).font(.caption2).accessibilityIdentifier("knot.composition")
                }
                if let report = model.suiteText {
                    Text(report).font(.caption2).accessibilityIdentifier("knot.recording-suite")
                }
                if model.intentCheckPassed {
                    Text("Directional recording passed").font(.caption2)
                }
            #endif
        }
        .padding(.horizontal, 4)
    }

    private var recordButton: some View {
        Button(action: model.press) {
            Image(systemName: symbol)
                .font(.title2)
                .frame(width: 88, height: 88)
                .contentShape(.circle)
                .foregroundStyle(model.phase.isRecording && !dimmed ? Color.white : Color.primary)
                .background {
                    if model.phase.isRecording && !dimmed {
                        Circle().fill(theme.colors[.recording])
                    }
                }
                .glassEffect(in: .circle)
        }
        .buttonStyle(.plain)
        .disabled(model.controlDisabled)
        .handGestureShortcut(.primaryAction, isEnabled: !model.controlDisabled)
        .accessibilityLabel(model.phase.isRecording ? "Stop recording" : "Start recording")
        .accessibilityIdentifier("knot.record")
    }

    private var symbol: String {
        if model.phase.isRecording { return "stop.fill" }
        if model.phase == .starting { return "mic.fill" }
        switch model.status {
        case .stopped(.saved), .stoppedEarly(_, .saved?): return "checkmark"
        case .couldNotStart: return "mic.slash"
        default: return "mic"
        }
    }
}
