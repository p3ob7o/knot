import Foundation
import KnotCore

#if os(macOS)
    import notify
#endif

/// The notice carries no data and may coalesce. Each observer checks its own store's counter.
public struct DarwinProcessNotifier: ProcessNotifier {
    private static let name = "com.p3ob7o.knot.store.changed"

    public init() {}

    public func postStoreChanged() {
        #if os(macOS)
            _ = notify_post(Self.name)
        #endif
    }

    public func storeChanges() -> AsyncStream<Void> {
        #if os(macOS)
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            var token: Int32 = 0
            let status = notify_register_dispatch(Self.name, &token, .global(qos: .utility)) { _ in
                continuation.yield(())
            }
            if status == NOTIFY_STATUS_OK {
                continuation.onTermination = { [token] _ in _ = notify_cancel(token) }
            } else {
                continuation.finish()
            }
            return stream
        #else
            return AsyncStream { $0.finish() }
        #endif
    }
}
