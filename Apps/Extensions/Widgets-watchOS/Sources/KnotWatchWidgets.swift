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

struct WatchLauncherEntry: TimelineEntry {
    let date: Date
    var startedAt: Date?
    var expiresAt: Date?
    var waiting = 0
    var failed = 0

    static func read(at date: Date) -> Self {
        var entry = Self(date: date)
        guard case .present(let suite) = WatchAppGroup(info: Bundle.main.infoDictionary ?? [:]),
            let defaults = UserDefaults(suiteName: suite)
        else { return entry }

        if let counts = defaults.array(forKey: WatchLauncherDefaults.countsKey) as? [Int], counts.count == 2 {
            entry.waiting = counts[0]
            entry.failed = counts[1]
        }
        let live = WatchLauncherDefaults.liveRecording(in: defaults, at: date)
        entry.startedAt = live?.start
        entry.expiresAt = live?.expiry
        return entry
    }

    var symbol: String {
        if startedAt != nil { return "mic.fill" }
        if failed > 0 { return "exclamationmark.triangle" }
        if waiting > 0 { return "arrow.up.circle" }
        return "mic"
    }

    var title: Text {
        if startedAt != nil { return Text("Recording") }
        if failed > 0, waiting > 0 { return Text("\(waiting) waiting, \(failed) failed") }
        if failed > 0 { return Text("\(failed) failed") }
        if waiting > 0 { return Text("\(waiting) waiting") }
        return Text("Start recording")
    }
}

struct WatchLauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchLauncherEntry { WatchLauncherEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (WatchLauncherEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : .read(at: .now))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<WatchLauncherEntry>) -> Void) {
        let entry = WatchLauncherEntry.read(at: .now)
        if let expiresAt = entry.expiresAt {
            // If WidgetKit cannot fetch another snapshot in time, switch away from the live
            // entry at expiry instead of leaving a timer running after a crash.
            let fallback = WatchLauncherEntry(date: expiresAt, waiting: entry.waiting, failed: entry.failed)
            completion(Timeline(entries: [entry, fallback], policy: .after(expiresAt)))
        } else {
            completion(Timeline(entries: [entry], policy: .never))
        }
    }
}

struct RecordComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "knot.placeholder", provider: WatchLauncherProvider()) { entry in
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 1) {
                    Image(systemName: entry.symbol)
                    if let startedAt = entry.startedAt {
                        Text(
                            timerInterval: startedAt...max(startedAt, entry.expiresAt ?? .distantFuture),
                            countsDown: false, showsHours: false
                        )
                        .monospacedDigit()
                    } else if entry.waiting > 0 || entry.failed > 0 {
                        if entry.waiting > 0 && entry.failed > 0 {
                            Text("\(entry.waiting) / \(entry.failed)")
                        } else {
                            Text((entry.failed > 0 ? entry.failed : entry.waiting).formatted())
                        }
                    }
                }
                .font(.caption2)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.title)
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
        }
        .displayName("Record with Knot")
        .description("Open Knot and start a recording.")
    }
}

struct RecordControlLabel: View {
    let entry: WatchLauncherEntry

    var body: some View {
        Label {
            entry.title
        } icon: {
            Image(systemName: entry.symbol)
        }
    }
}

#Preview("Record complication", as: .accessoryCircular) {
    RecordComplication()
} timeline: {
    WatchLauncherEntry(date: .now)
    WatchLauncherEntry(date: .now, startedAt: .now.addingTimeInterval(-15))
    WatchLauncherEntry(date: .now, waiting: 2)
    WatchLauncherEntry(date: .now, waiting: 2, failed: 1)
}

#Preview("Record control states") {
    VStack {
        RecordControlLabel(entry: WatchLauncherEntry(date: .now))
        RecordControlLabel(entry: WatchLauncherEntry(date: .now, startedAt: .now))
        RecordControlLabel(entry: WatchLauncherEntry(date: .now, waiting: 2))
        RecordControlLabel(entry: WatchLauncherEntry(date: .now, failed: 1))
    }
}
