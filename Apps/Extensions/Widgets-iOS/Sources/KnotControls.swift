import Foundation
import KnotCore
import KnotIntents
import KnotUI
import SwiftUI
import WidgetKit

struct RecordControl: ControlWidget {
    static let kind = "knot.record"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind, provider: RecordingControlProvider()) { value in
            ControlWidgetToggle(isOn: value.isRecording, action: ToggleRecordingIntent()) {
                RecordControlLabel(isRecording: value.isRecording)
            } valueLabel: { isOn in
                if isOn, let startedAt = value.startedAt {
                    Text(
                        timerInterval: startedAt...startedAt.addingTimeInterval(Limits.longestRecording),
                        countsDown: false, showsHours: false
                    )
                    .monospacedDigit()
                } else if isOn {
                    Text("Recording")
                }
            }
            .tint(ColorPalette.designed[.record])
        }
        .displayName("Record")
        .description("Start or stop a voice recording in Knot.")
    }
}

struct NewNoteControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "knot.new-note") {
            ControlWidgetButton(action: OpenCaptureIntent()) {
                NewNoteControlLabel()
            }
        }
        .displayName("New note")
        .description("Open Knot to type.")
    }
}

struct SearchControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "knot.search") {
            ControlWidgetButton(action: OpenSearchIntent()) {
                SearchControlLabel()
            }
        }
        .displayName("Search")
        .description("Open Knot with search focused.")
    }
}

private struct RecordingControlProvider: ControlValueProvider {
    struct Value: Sendable {
        let isRecording: Bool
        let startedAt: Date?

        static let idle = Value(isRecording: false, startedAt: nil)
    }

    var previewValue: Value { .idle }

    func currentValue() async throws -> Value {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "KnotAppGroup") as? String,
            !group.isEmpty, let defaults = UserDefaults(suiteName: group),
            // This is the single snapshot key written by DefaultsRecordingStateStore.
            let data = defaults.data(forKey: "knot.recording-state"),
            let snapshot = try? JSONDecoder().decode(RecordingStateSnapshot.self, from: data),
            snapshot.phase == .recording,
            let saved = SavedRecordingState(snapshot), !saved.isStale(at: .now)
        else { return .idle }

        return Value(isRecording: true, startedAt: snapshot.startedAt)
    }
}

private struct RecordControlLabel: View {
    let isRecording: Bool

    var body: some View {
        Label(isRecording ? "Recording" : "Record", systemImage: isRecording ? "stop.fill" : "mic")
            .controlWidgetActionHint(isRecording ? "Stop recording" : "Start recording")
    }
}

private struct NewNoteControlLabel: View {
    var body: some View {
        Label("New note", systemImage: "square.and.pencil")
    }
}

private struct SearchControlLabel: View {
    var body: some View {
        Label("Search", systemImage: "magnifyingglass")
    }
}

#Preview("Control labels") {
    VStack(alignment: .leading, spacing: 16) {
        RecordControlLabel(isRecording: false)
        RecordControlLabel(isRecording: true)
        NewNoteControlLabel()
        SearchControlLabel()
    }
    .padding()
}
