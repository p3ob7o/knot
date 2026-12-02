import ActivityKit
import Foundation
import KnotCore
import KnotIntents

/// Looks up activities by capture ID so a fresh process can end an orphan.
struct LiveRecordingActivity: RecordingActivity {
    typealias LiveActivity = Activity<KnotRecordingAttributes>
    typealias Content = ActivityContent<KnotRecordingAttributes.ContentState>

    var isEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func start(captureID: CaptureID, content: RecordingActivityContent) throws(RecordingActivityError) {
        guard isEnabled else { throw .disabled }
        guard !Self.running.contains(where: { $0.attributes.captureID == captureID.description }) else {
            return
        }
        do {
            _ = try LiveActivity.request(
                attributes: KnotRecordingAttributes(captureID: captureID.description), content: Self.content(content))
        } catch let error as ActivityAuthorizationError {
            throw .refused(String(describing: error))
        } catch {
            // System error descriptions can include arbitrary strings. Keep the error type only.
            throw .other(String(reflecting: type(of: error)))
        }
    }

    func update(captureID: CaptureID, _ content: RecordingActivityContent) async {
        for activity in Self.running where activity.attributes.captureID == captureID.description {
            await activity.update(Self.content(content))
        }
    }

    func end(captureID: CaptureID, _ content: RecordingActivityContent, dismissAfter: Duration) async {
        let seconds = Double(dismissAfter.components.seconds) + Double(dismissAfter.components.attoseconds) / 1e18
        let policy: ActivityUIDismissalPolicy = seconds > 0 ? .after(Date.now.addingTimeInterval(seconds)) : .immediate
        for activity in Self.running where activity.attributes.captureID == captureID.description {
            await activity.end(Self.content(content), dismissalPolicy: policy)
        }
    }

    func endAll(except captureID: CaptureID?) async -> Int {
        let keep = captureID?.description
        let orphans = Self.running.filter { $0.attributes.captureID != keep }
        for orphan in orphans { await orphan.end(nil, dismissalPolicy: .immediate) }
        return orphans.count
    }

    static var running: [LiveActivity] {
        LiveActivity.activities.filter { $0.activityState != .ended && $0.activityState != .dismissed }
    }

    private static func content(_ content: RecordingActivityContent) -> Content {
        Content(
            state: .init(
                phase: content.phase, startedAt: content.startedAt, continuesNote: content.continuesNote,
                failureCode: content.failureCode),
            staleDate: content.staleDate)
    }
}
