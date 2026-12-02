import Foundation
import KnotCore
import KnotIntents
import KnotUI
import SwiftUI
import WidgetKit

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: KnotRecordingAttributes.self) { context in
            RecordingActivityCard(presentation: RecordingPresentation(context: context))
                .widgetURL(Self.captureURL)
        } dynamicIsland: { context in
            let presentation = RecordingPresentation(context: context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    presentation.symbol.accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if presentation.isRecording {
                        presentation.timer
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        presentation.status
                        Spacer()
                        presentation.action(openURL: Self.captureURL)
                    }
                }
            } compactLeading: {
                presentation.symbol
            } compactTrailing: {
                if presentation.isRecording {
                    presentation.timer
                } else {
                    Text(presentation.compactTitle)
                        .lineLimit(1)
                        .accessibilityHidden(true)
                }
            } minimal: {
                presentation.symbol
            }
            .widgetURL(Self.captureURL)
        }
        .supplementalActivityFamilies([.small])
    }

    fileprivate static var captureURL: URL? {
        guard let scheme = Bundle.main.object(forInfoDictionaryKey: "KnotURLScheme") as? String else {
            return nil
        }
        return URL(string: "\(scheme)://capture")
    }
}

private struct RecordingActivityCard: View {
    @Environment(\.activityFamily) private var family
    let presentation: RecordingPresentation

    var body: some View {
        if family == .small {
            HStack(spacing: 8) {
                presentation.symbol.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(presentation.title)
                            .font(.headline)
                        if presentation.isRecording {
                            presentation.timer
                        }
                    }
                    if let detail = presentation.detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal)
        } else {
            HStack(spacing: 12) {
                if presentation.isRecording {
                    Circle()
                        .fill(ColorPalette.designed[.record])
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                } else {
                    presentation.symbol.accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    presentation.status
                    if presentation.isRecording {
                        presentation.timer
                    }
                }
                Spacer(minLength: 0)
                presentation.action(openURL: RecordingLiveActivity.captureURL)
            }
            .padding()
        }
    }
}

private struct RecordingPresentation {
    let startedAt: Date
    let isRecording: Bool
    let title: LocalizedStringResource
    let compactTitle: LocalizedStringResource
    let detail: LocalizedStringResource?
    let systemImage: String
    private let phase: RecordingActivityPhase
    private var offersOpen = false

    init(context: ActivityViewContext<KnotRecordingAttributes>) {
        self.init(state: context.state, isStale: context.isStale)
    }

    init(state: KnotRecordingAttributes.ContentState, isStale: Bool) {
        startedAt = state.startedAt
        phase = state.phase
        isRecording = state.phase == .recording && !isStale

        switch state.phase {
        case .recording where isRecording:
            title = "Recording"
            compactTitle = title
            detail = state.continuesNote ? "Continuing a note" : "New note"
            systemImage = "mic.fill"
        case .recording:
            title = "Recording status unavailable"
            compactTitle = "Stale"
            detail = nil
            systemImage = "mic.slash"
            offersOpen = true
        case .saving:
            title = "Saving"
            compactTitle = title
            detail = nil
            systemImage = "ellipsis"
        case .saved:
            let reason = Self.stopReason(state.failureCode)
            title = "Saved"
            compactTitle = reason == nil ? title : "Stopped"
            detail = reason
            systemImage = "checkmark"
        case .failed where state.failureCode == RecordingEnding.discarded.rawValue:
            title = "Short recording discarded"
            compactTitle = "Discarded"
            detail = "Nothing was kept."
            systemImage = "mic.slash"
        case .failed:
            title = "Could not start"
            compactTitle = "Failed"
            detail = Self.failureReason(state.failureCode)
            systemImage = "exclamationmark.triangle"
            offersOpen = true
        }
    }

    var symbol: some View {
        Image(systemName: systemImage)
            .foregroundStyle(isRecording ? ColorPalette.designed[.record] : .primary)
            .accessibilityLabel(Text(title))
    }

    var timer: some View {
        Text(
            timerInterval: startedAt...startedAt.addingTimeInterval(Limits.longestRecording),
            countsDown: false, showsHours: false
        )
        .monospacedDigit()
        .fixedSize(horizontal: true, vertical: false)
    }

    var status: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            if let detail = detail ?? (phase == .saved ? "Text is on its way." : nil) {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    func action(openURL: URL?) -> some View {
        if isRecording {
            Button(intent: StopRecordingIntent()) {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(ColorPalette.designed[.record])
            .accessibilityLabel("Stop recording")
        } else if offersOpen, let openURL {
            Link("Open Knot", destination: openURL)
                .buttonStyle(.bordered)
        }
    }

    /// The app sends the raw RecordingEnding value for terminal recorder outcomes.
    private static func stopReason(_ code: String?) -> LocalizedStringResource? {
        switch code.flatMap(RecordingEnding.init(rawValue:)) {
        case .limitReached: "Stopped at the 30-minute limit."
        case .interrupted: "Recording was interrupted."
        case .inputLost: "The microphone disconnected."
        case .diskFull: "This device ran out of space."
        case .writeFailed: "Knot couldn’t save more audio."
        case .recovered: "Recording was recovered."
        case .none, .stopped, .discarded: nil
        }
    }

    private static func failureReason(_ code: String?) -> LocalizedStringResource {
        switch code {
        case KnotError.microphonePermissionRefused.code.rawValue: "Allow microphone access in Settings."
        case KnotError.noInputDevice.code.rawValue: "No microphone is connected."
        case KnotError.tooLittleSpace.code.rawValue, KnotError.diskFull.code.rawValue:
            "There isn’t enough space to record."
        case KnotError.audioSessionBusy.code.rawValue: "The microphone is busy."
        case KnotError.writeFailed.code.rawValue: "Knot couldn’t save the recording file."
        case KnotError.appNotInForeground.code.rawValue: "Knot needs to be open to record."
        default: "Open Knot to try again."
        }
    }
}

#Preview("Stale recording") {
    let state = KnotRecordingAttributes.ContentState(phase: .recording, startedAt: .now, continuesNote: false)
    RecordingActivityCard(presentation: RecordingPresentation(state: state, isStale: true))
}

#Preview("Small Live Activity") {
    let state = KnotRecordingAttributes.ContentState(
        phase: .recording, startedAt: .now.addingTimeInterval(-12), continuesNote: true)
    RecordingActivityCard(presentation: RecordingPresentation(state: state, isStale: false))
        .environment(\.activityFamily, .small)
}
