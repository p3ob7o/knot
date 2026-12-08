import KnotUI
import Synchronization

/// One model uses this clock in a test. Advancing it wakes the model's current expiry task.
final class ManualRecordingClock: Sendable {
    private struct State {
        var time: Duration = .zero
        var requestedDeadline: Duration?
        var nextID: UInt64 = 0
        var waiters: [UInt64: AsyncStream<Void>.Continuation] = [:]
    }

    private let state = Mutex(State())

    var deadline: Duration? { state.withLock { $0.requestedDeadline } }

    func advance(by duration: Duration) {
        let continuations = state.withLock { state -> [AsyncStream<Void>.Continuation] in
            state.time += duration
            return Array(state.waiters.values)
        }
        for continuation in continuations {
            continuation.yield(())
        }
    }

    var clock: RecordingClock {
        RecordingClock(
            now: { self.state.withLock { $0.time } },
            sleepUntil: { deadline in
                let registration: (id: UInt64, stream: AsyncStream<Void>)? = self.state.withLock { state in
                    state.requestedDeadline = deadline
                    if state.time >= deadline { return nil }
                    let id = state.nextID
                    state.nextID &+= 1
                    let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                    state.waiters[id] = continuation
                    return (id, stream)
                }
                guard let (id, stream) = registration else {
                    try Task.checkCancellation()
                    return
                }
                defer {
                    let continuation = self.state.withLock { $0.waiters.removeValue(forKey: id) }
                    continuation?.finish()
                }
                for await _ in stream {
                    if self.state.withLock({ $0.time >= deadline }) { return }
                }
                try Task.checkCancellation()
            })
    }
}
