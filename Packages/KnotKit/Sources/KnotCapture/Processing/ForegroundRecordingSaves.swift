import KnotCore
import Synchronization

/// The saves that started in the foreground and may still be writing when the app backgrounds.
/// The engine tracks each save before it stops audio. The queue waits for those same saves
/// inside the UIKit grant, which can expire without cancelling the durable save.
public final class ForegroundRecordingSaves: Sendable {
    private let saves = Mutex<[SegmentID: [AsyncStream<Void>.Continuation]]>([:])

    public init() {}

    func begin(_ segment: SegmentID) -> @Sendable () -> Void {
        saves.withLock { $0[segment] = [] }
        return {
            let watchers = self.saves.withLock { $0.removeValue(forKey: segment) } ?? []
            for watcher in watchers { watcher.finish() }
        }
    }

    var pending: [SegmentID: AsyncStream<Void>] {
        saves.withLock { saves in
            var pending: [SegmentID: AsyncStream<Void>] = [:]
            for segment in Array(saves.keys) {
                let (finished, signal) = AsyncStream<Void>.makeStream()
                saves[segment]?.append(signal)
                pending[segment] = finished
            }
            return pending
        }
    }

    func contains(_ segment: SegmentID) -> Bool { saves.withLock { $0[segment] != nil } }
}
