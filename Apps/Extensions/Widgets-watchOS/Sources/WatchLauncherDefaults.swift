import Foundation
import KnotCore

/// The values shared by the two Watch processes. The recorder owns the recording snapshot.
enum WatchLauncherDefaults {
    static let recordingKey = "knot.recording-state"
    static let countsKey = "knot.watch.delivery-counts"

    static func liveRecording(in defaults: UserDefaults, at date: Date) -> (start: Date, expiry: Date)? {
        guard let data = defaults.data(forKey: recordingKey),
            let snapshot = try? JSONDecoder().decode(RecordingStateSnapshot.self, from: data),
            snapshot.phase == .recording, let start = snapshot.startedAt,
            let state = SavedRecordingState(snapshot), !state.isStale(at: date)
        else { return nil }

        return (start, state.heartbeatAt.addingTimeInterval(SavedRecordingState.staleAfter))
    }

    static func recordingURL(scheme: String?) -> URL? {
        guard let scheme, !scheme.isEmpty, !scheme.contains("$(") else { return nil }
        return URL(string: "\(scheme)://record")
    }
}
