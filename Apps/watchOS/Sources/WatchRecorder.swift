import Foundation
import KnotCore

struct WatchLevel: Sendable {
    let capture: CaptureID
    let peak: Float
}

/// The coordinator still owns the session. Forward its lifecycle events and send meter samples
/// to the screen through a bounded stream.
struct WatchRecorder: Recorder {
    let base: any Recorder
    let levels: AsyncStream<WatchLevel>.Continuation
    let recordingEnded: @Sendable () -> Void

    func prepare() async { await base.prepare() }
    func releasePreparation() async { await base.releasePreparation() }

    func start(_ request: RecordingRequest) async throws(KnotError) -> any RecordingSession {
        let session = try await base.start(request)
        return MeteredSession(base: session, levels: levels, recordingEnded: recordingEnded)
    }

    func recoverOrphans(currentLaunch: LaunchID) async throws(KnotError) -> [RecordedAudio] {
        try await base.recoverOrphans(currentLaunch: currentLaunch)
    }

    func convert(_ recording: RecordedAudio) async throws(KnotError) -> ConvertedRecording {
        try await base.convert(recording)
    }

    func removeWorkingFile(of capture: CaptureID) async throws(KnotError) {
        try await base.removeWorkingFile(of: capture)
    }
}

private final class MeteredSession: RecordingSession {
    let base: any RecordingSession
    let events: AsyncStream<RecordingEvent>
    private let relay: Task<Void, Never>

    init(
        base: any RecordingSession, levels: AsyncStream<WatchLevel>.Continuation,
        recordingEnded: @escaping @Sendable () -> Void
    ) {
        self.base = base
        let (events, sink) = AsyncStream.makeStream(of: RecordingEvent.self)
        self.events = events
        relay = Task {
            for await event in base.events {
                switch event {
                case .level(let peak, _):
                    levels.yield(WatchLevel(capture: base.captureID, peak: peak))
                case .ended:
                    // The recorder has already marked the shared state as stopping.
                    recordingEnded()
                    sink.yield(event)
                case .durable:
                    sink.yield(event)
                }
            }
            sink.finish()
        }
    }

    deinit { relay.cancel() }

    var captureID: CaptureID { base.captureID }
    var liveAudio: AsyncStream<AudioChunk> { base.liveAudio }

    func stop() async -> RecordedAudio {
        let audio = await base.stop()
        await relay.value
        return audio
    }

    func discard() async {
        await base.discard()
        await relay.value
    }
}
