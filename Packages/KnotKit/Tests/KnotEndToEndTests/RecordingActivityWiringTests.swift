import Foundation
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotApp
@testable import KnotCore

@Suite struct RecordingActivityWiringTests {
    @Test func intentStartKeepsAnActivityUntilTheRecordingStops() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let activity = ScriptedRecordingActivity()
        let orphan = CaptureID(uuid: UUID())
        activity.leaveActivity(of: orphan, RecordingActivityContent(phase: .recording, startedAt: .distantPast))
        var seams = LiveComposition.Seams.forTests
        seams.recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock())
        let composition = folder.compose(shell: ShellPorts(recordingActivity: activity), seams: seams)
        _ = await composition.runLaunchSequence()

        let environment = composition.environment
        let request = CaptureRequest(kind: .voice, surface: .intent)
        let first = try await environment.engine.press(
            Press(.tap, at: environment.clock.now()), recording: request, action: .start)
        guard case .started(let state) = first else {
            Issue.record("The intent did not start a recording.")
            return
        }
        #expect(state.recordingSurface == .intent)
        #expect(activity.activities.keys.sorted() == [state.captureID])
        let content = try #require(activity.activities[state.captureID])
        #expect(content.phase == .recording)
        let staleDate = try #require(content.staleDate)
        #expect(staleDate.timeIntervalSince(content.startedAt) >= RecordingStateSnapshot.freshness)

        let repeated = try await environment.engine.press(
            Press(.tap, at: environment.clock.now()), recording: request, action: .start)
        #expect(repeated == .ignored)
        _ = try await environment.engine.press(
            Press(.tap, at: environment.clock.now()), recording: request, action: .stop)
        #expect(activity.activities.isEmpty)
    }

    @Test func aRefusedBackgroundActivityCanBeRetriedInTheForeground() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let activity = ScriptedRecordingActivity()
        activity.refuseNextStart(with: .refused("visibility"))
        let lifecycle = FakeLifecycle(inForeground: false)
        var seams = LiveComposition.Seams.forTests
        seams.recorder = ScriptedRecorder(
            locations: folder.locations, layer: PosixFileLayer(), clock: SystemWallClock())
        seams.lifecycle = lifecycle
        let composition = folder.compose(shell: ShellPorts(recordingActivity: activity), seams: seams)
        _ = await composition.runLaunchSequence()

        let environment = composition.environment
        let request = CaptureRequest(kind: .voice, surface: .intent)
        let error = await #expect(throws: KnotError.self) {
            _ = try await environment.engine.press(
                Press(.tap, at: environment.clock.now()), recording: request, action: .start)
        }
        #expect(error?.code == KnotError.appNotInForeground.code)
        #expect(try await environment.notes.openCaptures().isEmpty)
        lifecycle.send(.cameForward)
        let retried = try await environment.engine.press(
            Press(.tap, at: environment.clock.now()), recording: request, action: .start)
        guard case .started(let state) = retried else {
            Issue.record("The foreground retry did not start.")
            return
        }
        _ = try await environment.engine.end(state.captureID)
        #expect(activity.activities.isEmpty)
    }
}
