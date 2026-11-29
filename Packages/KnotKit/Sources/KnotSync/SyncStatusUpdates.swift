import Foundation
import KnotCore
import Synchronization

/// Subscribe and yield under the same lock so the initial value cannot race a change.
final class SyncStatusUpdates: Sendable {
    private struct State {
        var status = SyncStatus.off
        var listeners: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]
    }

    private let state = Mutex(State())

    func subscribe() -> AsyncStream<SyncStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: SyncStatus.self)
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
        }
        state.withLock {
            $0.listeners[id] = continuation
            continuation.yield($0.status)
        }
        return stream
    }

    func publish(_ status: SyncStatus, repeatCurrent: Bool = false) {
        state.withLock {
            guard repeatCurrent || $0.status != status else { return }
            $0.status = status
            for listener in $0.listeners.values { listener.yield(status) }
        }
    }
}
