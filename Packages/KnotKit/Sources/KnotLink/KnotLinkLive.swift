import Foundation
import KnotCore

#if os(iOS) || os(watchOS)
    import WatchConnectivity
#endif

/// Live entry points for the Watch outbox, coordinator and iPhone inbox.
public enum KnotLinkLive {
    /// KnotApp's existing environment-only hook. The iPhone endpoint needs the resolved
    /// locations and the recovery-aware ingest trigger, which the environment does not carry.
    public static func wire(_ environment: AppEnvironment) -> AppEnvironment {
        environment
    }

    #if os(iOS)
        /// Creates the retained iPhone endpoint using the composition's resolved inbox and ingest.
        public static func wire(
            locations: StoreLocations, layer: any FileLayer,
            ingest: @escaping @Sendable (CaptureID) async -> Void
        ) -> PhoneWatchLink? {
            guard canUseSession else { return nil }
            return wire(
                locations: locations, layer: layer, transport: WCSessionLinkTransport(buffersEvents: false),
                ingest: ingest)
        }
    #endif

    /// Creates the iPhone endpoint with a caller-provided transport.
    public static func wire(
        locations: StoreLocations, layer: any FileLayer, transport: any LinkTransport,
        ingest: @escaping @Sendable (CaptureID) async -> Void
    ) -> PhoneWatchLink {
        PhoneWatchLink(transport: transport, locations: locations, layer: layer, ingest: ingest)
    }

    /// The Watch app's link. Tests, previews and simulators use an unreachable counterpart.
    public static func wire(_ environment: AppEnvironment, locations: StoreLocations) -> AppEnvironment {
        #if os(watchOS)
            if canUseSession {
                return wire(environment, locations: locations, transport: WCSessionLinkTransport())
            }
        #endif
        return wire(environment, locations: locations, transport: UnreachableIPhoneTransport())
    }

    #if os(iOS) || os(watchOS)
        private static var canUseSession: Bool {
            let process = ProcessSigns.current
            return !process.holds(.test) && !process.holds(.simulator)
                && process.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" && WCSession.isSupported()
        }
    #endif

    /// The Watch's link: an `OutboxLink` over `transport`, with its outbox in `locations`
    /// (`StoreLocations.outbox`, in the Watch app's own container), on the environment's clock.
    /// Tests pass a transport of their own here.
    public static func wire(
        _ environment: AppEnvironment, locations: StoreLocations, transport: any LinkTransport
    ) -> AppEnvironment {
        var wired = environment
        wired.watchLink = OutboxLink(
            outbox: WatchOutbox(locations: locations), transport: transport, clock: environment.clock)
        return wired
    }

    /// The Watch's sequence of record, convert and send, over the environment's recorder and the
    /// link that `wire(_:locations:)` made. `nil` when the environment has no such link.
    /// The Watch app calls `launch()` on it once, at launch, and sends it every press.
    public static func coordinator(for environment: AppEnvironment, launchID: LaunchID, device: DeviceID)
        -> WatchCoordinator?
    {
        guard let link = environment.watchLink as? OutboxLink else { return nil }
        return WatchCoordinator(
            recorder: environment.recorder, link: link, ids: environment.ids, clock: environment.clock,
            launchID: launchID, device: device, recordingState: environment.recordingState)
    }
}
