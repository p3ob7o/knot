import Foundation
import KnotCore
import KnotStore

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

public enum KnotSyncLive {
    static func permitsCloudKit(in signs: ProcessSigns) -> Bool { !signs.holds(.test) }

    /// The app supplies a store accessor that refuses until the real store is open.
    /// Signature and feature checks happen before the runtime can construct a container.
    public static func wire(
        _ environment: AppEnvironment, containerIdentifier: String? = nil,
        store: (@Sendable () throws(KnotError) -> SyncRepository)? = nil
    ) -> AppEnvironment {
        guard permitsCloudKit(in: .current), environment.gates.isOpen(.sync), let containerIdentifier,
            let store,
            Bundle.main.bundleURL.pathExtension == "app",
            Bundle.main.object(forInfoDictionaryKey: "KnotSyncAvailable") as? String == "YES",
            let signed = SignedCloudConfiguration.read(identifier: containerIdentifier)
        else { return environment }
        var wired = environment
        let engine = LiveSyncEngine(
            signed: signed, store: store, local: environment.fetcher, files: environment.assets,
            settings: environment.settings, notes: environment.notes, clock: environment.clock)
        wired.sync = engine
        wired.fetcher = engine
        return wired
    }

    public static func monitor(_ engine: any SyncEngine) async {
        guard let engine = engine as? LiveSyncEngine else { return }
        await MainActor.run {
            #if os(macOS)
                NSApplication.shared.registerForRemoteNotifications()
            #elseif os(iOS)
                UIApplication.shared.registerForRemoteNotifications()
            #endif
        }
        await engine.monitor()
    }

    public static func appCameForward(_ engine: any SyncEngine) async {
        await (engine as? LiveSyncEngine)?.wake()
    }

    public static func close(_ engine: any SyncEngine) async {
        await (engine as? LiveSyncEngine)?.close()
    }

    public static func assetMetadataLookup(_ engine: any SyncEngine)
        -> (@Sendable (AssetID) async throws(KnotError) -> Asset?)?
    {
        guard let live = engine as? LiveSyncEngine else { return nil }
        return { [weak live] (id) throws(KnotError) in try await live?.metadata(id) }
    }
}
