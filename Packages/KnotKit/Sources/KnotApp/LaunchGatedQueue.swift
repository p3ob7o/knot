import Foundation
import KnotCapture
import KnotCore
import Synchronization

/// The processing queue as the live environment holds it: no job runs before the launch's
/// recovery and ingest have ended (docs/architecture.md §13), so the queue never works on a
/// half-recovered store.
///
/// Until the launch releases it, a wake from the engine, from ingest or from recovery is held:
/// the store wrote the job, and the release wakes the queue for every job it finds. A drain
/// that a caller asks for meanwhile runs nothing and ends yielded, since work may wait.
final class LaunchGatedQueue: ProcessingQueue {
    private struct State {
        var queue: StandardProcessingQueue?
        var released = false
        var listeners: [UUID: AsyncStream<Job>.Continuation] = [:]
        var relay: Task<Void, Never>?
    }

    private let state = Mutex(State())

    deinit {
        let (relay, listeners) = state.withLock { ($0.relay, Array($0.listeners.values)) }
        relay?.cancel()
        for listener in listeners { listener.finish() }
    }

    var isReleased: Bool { state.withLock { $0.released } }

    private var releasedQueue: StandardProcessingQueue? {
        state.withLock { $0.released ? $0.queue : nil }
    }

    /// Installs the queue for the opened store. Subscribe before recovery can resume jobs,
    /// including for callers that asked for the job stream before launch.
    func install(_ queue: StandardProcessingQueue) {
        let jobs = queue.jobs()
        state.withLock { state in
            state.queue = queue
            state.relay = Task { [weak self] in
                for await job in jobs {
                    guard let self else { return }
                    let listeners = self.state.withLock { Array($0.listeners.values) }
                    for listener in listeners { listener.yield(job) }
                }
            }
        }
    }

    func resume() async throws(KnotError) {
        guard let queue = state.withLock({ $0.queue }) else { throw KnotError.storeNotOpen }
        try await queue.resume()
    }

    func enqueue(_ segment: SegmentID) async throws(KnotError) {
        try await releasedQueue?.enqueue(segment)
    }

    func drain(using runner: any BackgroundRunner, progress: @escaping @Sendable (BackgroundProgress) -> Void) async
        -> DrainResult
    {
        guard let queue = releasedQueue else { return .yielded }
        return await queue.drain(using: runner, progress: progress)
    }

    func jobs() -> AsyncStream<Job> {
        let (stream, continuation) = AsyncStream.makeStream(of: Job.self)
        let id = UUID()
        state.withLock { $0.listeners[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.listeners.removeValue(forKey: id) }
        }
        return stream
    }

    /// Lets jobs run, and wakes the queue for those that wait.
    func release() async {
        let queue = state.withLock { state in
            state.released = true
            return state.queue
        }
        await queue?.wake()
    }

    /// Wakes the queue once it is released, as when the speech model arrives.
    func wake() async {
        await releasedQueue?.wake()
    }
}

/// The capture engine as the live environment holds it: the one engine, with a typed save
/// timed from the call to the answer that it is durable (docs/product-spec.md §14).
struct TimedCaptureEngine: CaptureEngine {
    let inner: StandardCaptureEngine
    let timings: SignpostTimings

    func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState {
        guard request.kind == .typed, request.text != nil else { return try await inner.begin(request) }
        let interval = timings.begin(.typedTextOnDisk)
        let state = try await inner.begin(request)
        interval.end()
        return state
    }

    func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState {
        guard case .text = content else { return try await inner.update(capture, with: content) }
        let interval = timings.begin(.typedTextOnDisk)
        let state = try await inner.update(capture, with: content)
        interval.end()
        return state
    }

    func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState { try await inner.end(capture) }

    func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState { try await inner.discard(capture) }

    func states() -> AsyncStream<CaptureState> { inner.states() }

    func live(_ capture: CaptureID) -> AsyncStream<LiveCaptureEvent> { inner.live(capture) }

    func press(_ press: Press, recording request: CaptureRequest) async throws(KnotError) -> RecordingPressOutcome {
        try await inner.press(press, recording: request)
    }

    func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
        -> RecordingPressOutcome
    {
        try await inner.press(press, recording: request, action: action)
    }
}
