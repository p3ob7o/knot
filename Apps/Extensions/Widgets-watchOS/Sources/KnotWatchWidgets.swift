import KnotCore
import KnotIntents
import SwiftUI
import WidgetKit

@main
struct KnotWatchWidgets: WidgetBundle {
    var body: some Widget {
        RecordComplication()
        RecordControl()
    }
}

struct WatchLauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchLauncherEntry { WatchLauncherEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (WatchLauncherEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : .read(at: .now))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<WatchLauncherEntry>) -> Void) {
        completion(WatchLauncherEntry.read(at: .now).timeline())
    }
}

struct RecordComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "knot.placeholder", provider: WatchLauncherProvider()) { entry in
            ZStack {
                AccessoryWidgetBackground()
                if entry.showsMark {
                    Image("KnotMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 24, height: 28)
                        .widgetAccentable()
                } else {
                    VStack(spacing: 1) {
                        Image(systemName: entry.symbol)
                            .font(.body)
                            .foregroundStyle(entry.startedAt != nil ? Color.red : Color.primary)
                            .widgetAccentable()
                        if let startedAt = entry.startedAt {
                            Text(
                                timerInterval: startedAt...max(startedAt, entry.expiresAt ?? .distantFuture),
                                countsDown: false, showsHours: false
                            )
                            .monospacedDigit()
                        } else if entry.waiting > 0 && entry.failed > 0 {
                            Text("\(entry.waiting) / \(entry.failed)")
                        } else if entry.waiting > 0 || entry.failed > 0 {
                            Text(max(entry.failed, entry.waiting).formatted())
                        }
                    }
                    .font(.footnote)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(entry.title))
            .widgetURL(
                WatchLauncherDefaults.recordingURL(
                    scheme: Bundle.main.object(forInfoDictionaryKey: "KnotURLScheme") as? String)
            )
            .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("Record with Knot")
        .supportedFamilies([.accessoryCircular])
    }
}

struct WatchControlProvider: ControlValueProvider {
    var previewValue: WatchLauncherEntry { WatchLauncherEntry(date: .now) }
    func currentValue() async throws -> WatchLauncherEntry { .read(at: .now) }
}

struct RecordControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "knot.watch.record", provider: WatchControlProvider()) { entry in
            ControlWidgetButton(action: StartRecordingIntent()) {
                RecordControlLabel(entry: entry)
            }
            .tint(entry.startedAt != nil ? Color.red : nil)
        }
        .displayName("Record with Knot")
        .description("Open Knot and start a recording.")
    }
}

struct RecordControlLabel: View {
    let entry: WatchLauncherEntry

    var body: some View {
        let isRecording = entry.startedAt != nil
        Label {
            Text(isRecording ? "Recording" : "Record")
        } icon: {
            Image(systemName: isRecording ? "stop.fill" : "mic")
                .foregroundStyle(isRecording ? Color.red : Color.primary)
        }
    }
}

#Preview("Record complication", as: .accessoryCircular) {
    RecordComplication()
} timeline: {
    WatchLauncherEntry(date: .now)
    WatchLauncherEntry(date: .now, startedAt: .now.addingTimeInterval(-15))
    WatchLauncherEntry(date: .now, recordingIsUnknown: true)
    WatchLauncherEntry(date: .now, waiting: 2)
    WatchLauncherEntry(date: .now, waiting: 2, failed: 1)
}

#Preview("Record control states") {
    VStack {
        RecordControlLabel(entry: WatchLauncherEntry(date: .now))
        RecordControlLabel(entry: WatchLauncherEntry(date: .now, startedAt: .now))
    }
}
