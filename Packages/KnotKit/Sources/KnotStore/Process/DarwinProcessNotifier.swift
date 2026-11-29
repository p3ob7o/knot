import Foundation
import KnotCore

#if os(macOS)
    import notify
#endif

/// Same-store processes share a name. A notice carries no data and may coalesce.
public struct DarwinProcessNotifier: ProcessNotifier {
    private let name: String

    public init(storeID: StoreID) { name = "com.p3ob7o.knot.store.changed." + storeID.description }

    public func postStoreChanged() {
        #if os(macOS)
            _ = notify_post(name)
        #endif
    }

    public func storeChanges() -> AsyncStream<Void> {
        #if os(macOS)
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            var token: Int32 = 0
            let status = notify_register_dispatch(name, &token, .global(qos: .utility)) { _ in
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
