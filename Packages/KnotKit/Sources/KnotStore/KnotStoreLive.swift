import Foundation
import KnotCore

/// An opened store and the ports it fills: `NoteStore`, `AssetStore`, `SettingsStore` and the
/// local-only `AssetFetcher` (docs/architecture.md §5).
public struct OpenedStore: Sendable {
    public let database: StoreDatabase
    public let notes: NoteRepository
    public let assets: AssetRepository
    public let settings: StoreSettings
    public let fetcher: LocalAssetFetcher
    public let installIdentity: any InstallIdentity
    public let notifier: DarwinProcessNotifier
    public let sync: SyncRepository

    /// Opens the store at `locations` and makes its ports.
    ///
    /// - Parameters:
    ///   - settingsSuite: the named defaults suite of this device's settings.
    ///   - toolAccessCheck: overrides the tool's default check of command-line access in the suite.
    public static func open(
        locations: StoreLocations, role: StoreRole, settingsSuite: String, clock: any WallClock = SystemWallClock(),
        ids: any IDGenerator = SystemIDGenerator(), creation: StoreCreation = StoreCreation(),
        hooks: StoreHooks = StoreHooks(), installIdentity: (any InstallIdentity)? = nil,
        toolAccessCheck: (@Sendable () -> Bool)? = nil
    ) throws(KnotError) -> OpenedStore {
        let accessCheck: (@Sendable () -> Bool)?
        if role == .tool, toolAccessCheck == nil {
            accessCheck = {
                UserDefaults(suiteName: settingsSuite)?.bool(forKey: SettingKey.commandLineAccess.rawValue) == true
            }
        } else {
            accessCheck = toolAccessCheck
        }
        let database = try StoreDatabase.open(
            locations: locations, role: role, clock: clock, ids: ids, creation: creation, hooks: hooks,
            installIdentity: installIdentity, toolAccessCheck: accessCheck)
        return try OpenedStore(database: database, settingsSuite: settingsSuite)
    }

    /// The ports of a store that is already open.
    public init(database: StoreDatabase, settingsSuite: String) throws(KnotError) {
        self.database = database
        installIdentity = database.installIdentity
        notifier = DarwinProcessNotifier()
        notes = NoteRepository(database: database, notifier: notifier)
        sync = SyncRepository(notes: notes)
        assets = AssetRepository(locations: database.locations, database: database)
        settings = try StoreSettings(database: database, suiteName: settingsSuite)
        fetcher = LocalAssetFetcher(notes: notes, assets: assets)
    }
}

/// The live entry point of KnotStore. It provides `NoteStore`, `AssetStore`, `SettingsStore`
/// and the local-only `AssetFetcher`.
///
/// A store needs a place, which only the app shell or the tool knows: it resolves its
/// `StoreLocations`, opens the store with `OpenedStore.open`, and passes it here. Without one,
/// the environment comes back as it was given, its store ports still the unavailable ones.
/// KnotApp calls it when it builds `.live`, so this package wires itself in without editing
/// `Sources/KnotApp/`.
public enum KnotStoreLive {
    public static func wire(_ environment: AppEnvironment) -> AppEnvironment {
        wire(environment, bundleExtension: Bundle.main.bundleURL.pathExtension)
    }

    static func wire(_ environment: AppEnvironment, bundleExtension: String) -> AppEnvironment {
        var environment = environment
        if let identity = KeychainInstallIdentity.forAppProcess() { environment.installIdentity = identity }
        #if os(macOS)
            // The Mac app listens before it opens a store. The command-line tool gets its port
            // from its opened store. Package clients and other platforms have no app listener.
            if bundleExtension == "app" { environment.notifier = DarwinProcessNotifier() }
        #endif
        return environment
    }

    public static func wire(_ environment: AppEnvironment, store: OpenedStore) -> AppEnvironment {
        var environment = environment
        environment.notes = store.notes
        environment.assets = store.assets
        environment.settings = store.settings
        environment.fetcher = store.fetcher
        environment.installIdentity = store.installIdentity
        environment.notifier = store.notifier
        return environment
    }
}
