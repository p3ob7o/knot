import Foundation
import WidgetKit

struct WatchLauncherEntry: TimelineEntry {
    let date: Date
    var startedAt: Date?
    var expiresAt: Date?
    var waiting = 0
    var failed = 0
    var recordingIsUnknown = false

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

    func timeline() -> Timeline<Self> {
        guard let expiresAt else { return Timeline(entries: [self], policy: .never) }
        // The last heartbeat expired. WidgetKit can defer the reload even if the recorder
        // is still publishing fresh heartbeats, so the fallback only identifies the app.
        let fallback = Self(date: expiresAt, recordingIsUnknown: true)
        return Timeline(entries: [self, fallback], policy: .after(expiresAt))
    }

    var showsMark: Bool {
        !recordingIsUnknown && startedAt == nil && waiting == 0 && failed == 0
    }

    var symbol: String {
        if recordingIsUnknown { return "waveform" }
        if startedAt != nil { return "mic.fill" }
        if failed > 0 { return "exclamationmark.triangle.fill" }
        if waiting > 0 { return "arrow.up.circle" }
        return "mic"
    }

    var title: LocalizedStringResource {
        if recordingIsUnknown { return "Knot" }
        if startedAt != nil { return "Recording" }
        if failed > 0, waiting > 0 {
            return failed == 1
                ? "\(waiting) waiting, \(failed) needs you"
                : "\(waiting) waiting, \(failed) need you"
        }
        if failed > 0 {
            return failed == 1 ? "\(failed) needs you" : "\(failed) need you"
        }
        if waiting > 0 { return "\(waiting) waiting" }
        return "Record"
    }
}
