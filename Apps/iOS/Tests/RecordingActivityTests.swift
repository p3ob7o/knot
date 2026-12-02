import ActivityKit
import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import Knot

@Suite(.serialized)
struct RecordingActivityTests {
    @Test(.tags(.contract))
    func recordingActivityLifecycle() async throws {
        _ = await Shell.processApp.runLaunchSequence()
        let activity = LiveRecordingActivity()
        _ = await activity.endAll(except: nil)
        #expect(activity.isEnabled)
        let capture = CaptureID(uuid: UUID())
        let orphan = CaptureID(uuid: UUID())
        let startedAt = Date.now
        let expires = startedAt.addingTimeInterval(RecordingStateSnapshot.freshness)
        try activity.start(
            captureID: capture,
            content: RecordingActivityContent(phase: .recording, startedAt: startedAt, staleDate: expires))
        let initial = try #require(Self.content(of: capture))
        #expect(initial.state.phase == .recording)
        #expect(initial.state.startedAt == startedAt)
        #expect(initial.staleDate == expires)

        await activity.update(
            captureID: capture, RecordingActivityContent(phase: .saving, startedAt: startedAt, continuesNote: true))
        await SuiteWait.until("ActivityKit to publish the saving phase", limit: .seconds(30)) {
            Self.content(of: capture)?.state.phase == .saving
        }
        #expect(Self.content(of: capture)?.state.continuesNote == true)
        await activity.update(
            captureID: orphan, RecordingActivityContent(phase: .failed, startedAt: startedAt))
        #expect(Self.content(of: orphan) == nil)

        let failure = KnotError.microphonePermissionRefused.code.rawValue
        try activity.start(
            captureID: orphan,
            content: RecordingActivityContent(phase: .failed, startedAt: startedAt, failureCode: failure))
        #expect(Self.content(of: orphan)?.state.phase == .failed)
        #expect(Self.content(of: orphan)?.state.failureCode == failure)
        #expect(await activity.endAll(except: capture) == 1)
        await SuiteWait.until("ActivityKit to end the orphan", limit: .seconds(30)) {
            Self.content(of: orphan) == nil
        }
        #expect(Self.content(of: capture)?.state.phase == .saving)
        await activity.end(
            captureID: capture, RecordingActivityContent(phase: .saved, startedAt: startedAt), dismissAfter: .seconds(4)
        )
        await SuiteWait.until("ActivityKit to end the saved activity", limit: .seconds(30)) {
            Self.content(of: capture) == nil
        }
        #expect(await activity.endAll(except: nil) == 0)
    }

    private static func content(of capture: CaptureID) -> LiveRecordingActivity.Content? {
        LiveRecordingActivity.running.first { $0.attributes.captureID == capture.description }?.content
    }

    @Test func controlsReloadOnlyAfterAChangedPhaseIsWritten() {
        let state = InMemoryRecordingStateStore()
        let phases = Mutex<[RecordingPhase]>([])
        let observed = IOSControlRecordingState(store: state) {
            phases.withLock { $0.append(state.read().phase) }
        }
        let now = Date.now
        observed.write(.idle)
        observed.write(RecordingStateSnapshot(phase: .starting, heartbeat: now))
        observed.write(RecordingStateSnapshot(phase: .recording, heartbeat: now))
        observed.write(RecordingStateSnapshot(phase: .recording, heartbeat: now.addingTimeInterval(1)))
        observed.write(RecordingStateSnapshot(phase: .stopping, heartbeat: now))
        observed.write(.idle)
        #expect(phases.withLock { $0 } == [.starting, .recording, .stopping, .idle])
    }
}
