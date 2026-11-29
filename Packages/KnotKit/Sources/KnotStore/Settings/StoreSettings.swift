import CryptoKit
import Foundation
import GRDB
import KnotCore
import Synchronization

/// The store's `SettingsStore` (docs/architecture.md §5 and §7; docs/product-spec.md §11).
///
/// The synced settings, the append window, the cleanup switch and the English variant, live in
/// the store's `setting` table: the record-a-capture transaction reads the window there, and
/// sync carries them through `change_log`. This device's own settings live in a named defaults
/// suite, so the Mac can read its hotkey even when the store will not open. Nothing here reads
/// the standard defaults domain, which the retired app still owns.
///
/// Every save is published once it commits, in the order the saves commit, and a subscriber
/// gets the settings current when it joined, then each later change.
public final class StoreSettings: SettingsStore {
    private let database: StoreDatabase
    private let suiteName: String
    /// A local save ID per suite. The key keeps the suite name out of the database.
    private let deviceSaveKey: String
    private let devicePublication: DevicePublication
    private let view: View
    private let observer: UUID

    private struct Watched {
        var value: Settings
        var watchers: [UUID: AsyncStream<Settings>.Continuation] = [:]
    }

    private final class DevicePublication: Sendable {
        let lock = Mutex(())
    }

    private static let devicePublications = Mutex<[String: DevicePublication]>([:])

    /// - Parameter suiteName: the named defaults suite of this device's settings, never the
    ///   standard domain.
    public init(database: StoreDatabase, suiteName: String) throws(KnotError) {
        self.database = database
        self.suiteName = suiteName
        devicePublication = Self.devicePublications.withLock { publications in
            if let existing = publications[suiteName] { return existing }
            let publication = DevicePublication()
            publications[suiteName] = publication
            return publication
        }
        let suiteDigest = Data(SHA256.hash(data: Data(suiteName.utf8))).base64EncodedString()
        deviceSaveKey = "local-device-settings-save-id/" + suiteDigest
        guard UserDefaults(suiteName: suiteName) != nil else { throw KnotError.unexpected }
        let synced: Synced
        do {
            synced = try database.pool.read { db in
                try database.checkToolTransaction(db)
                return try Self.synced(in: db)
            }
        } catch {
            throw StoreErrors.knotError(error)
        }
        let view = View(synced: synced, suiteName: suiteName, database: database)
        self.view = view
        observer = database.syncSettings.observe { [weak view] value in view?.publish(value) }
    }

    deinit {
        database.syncSettings.remove(observer)
    }

    private final class View: Sendable {
        let current: Mutex<Watched>
        let suiteName: String
        let database: StoreDatabase

        init(synced: Synced, suiteName: String, database: StoreDatabase) {
            self.suiteName = suiteName
            self.database = database
            current = Mutex(Watched(value: StoreSettings.merge(synced, device: StoreSettings.device(suiteName))))
        }

        func publish(_ synced: Synced) {
            let value = StoreSettings.merge(synced, device: StoreSettings.device(suiteName))
            let closed = current.withLock { watched -> [AsyncStream<Settings>.Continuation] in
                watched.value = value
                if !watched.watchers.isEmpty, (try? database.checkToolAccess()) == nil {
                    let closed = Array(watched.watchers.values)
                    watched.watchers.removeAll()
                    return closed
                }
                for watcher in watched.watchers.values { watcher.yield(value) }
                return []
            }
            for watcher in closed { watcher.finish() }
        }
    }

    public func load() async throws(KnotError) -> Settings {
        let synced: Synced
        do {
            synced = try await database.pool.read { [database] db in
                try database.checkToolTransaction(db)
                return try Self.synced(in: db)
            }
        } catch {
            throw StoreErrors.knotError(error)
        }
        return Self.merge(synced, device: Self.device(suiteName))
    }

    public func save(_ settings: Settings) async throws(KnotError) {
        try await write(synced: Synced(settings), device: settings)
    }

    /// The synced settings as sync brings them: the append window, the cleanup switch and the
    /// English variant change, and this device's own stay. WP-10's second pull request puts it
    /// behind the interface for sync.
    public func applySynced(_ settings: Settings) async throws(KnotError) {
        try await write(synced: Synced(settings), device: nil)
    }

    public func changes() -> AsyncStream<Settings> {
        let (stream, continuation) = AsyncStream.makeStream(of: Settings.self)
        let key = UUID()
        // The current value is given under the lock that records the subscriber, so no change
        // reaches it first.
        let subscribed = view.current.withLock { watched in
            guard (try? database.checkToolAccess()) != nil else { return false }
            continuation.yield(watched.value)
            watched.watchers[key] = continuation
            return true
        }
        guard subscribed else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak view] _ in
            _ = view?.current.withLock { $0.watchers.removeValue(forKey: key) }
        }
        guard database.role == .tool else { return stream }
        return AsyncStream(
            unfolding: { [database] in
                guard (try? await database.checkToolAccess()) != nil else {
                    continuation.finish()
                    return nil
                }
                var iterator = stream.makeAsyncIterator()
                guard let value = await iterator.next(), (try? await database.checkToolAccess()) != nil else {
                    continuation.finish()
                    return nil
                }
                return value
            },
            onCancel: { continuation.finish() })
    }

    /// Commits the synced settings before publishing any device settings. Both phases run on
    /// the writer's queue. The second phase checks whether another handle committed a newer save.
    private func write(synced: Synced, device: Settings?) async throws(KnotError) {
        let saveID = device.map { _ in UUID().uuidString }
        do {
            let (order, publication) = try await database.pool.writeWithoutTransaction {
                [self] db
                    -> (Int, Result<Synced, KnotError>) in
                try db.inTransaction(.immediate) {
                    try database.checkToolTransaction(db)
                    try synced.write(in: db)
                    if let saveID { try recordDeviceSave(saveID, in: db) }
                    return .commit
                }
                let order = database.syncSettings.nextPublication()
                guard let device, let saveID else { return (order, .success(synced)) }
                let publication = devicePublication.lock.withLock { _ in
                    Result {
                        var latest: String?
                        var current = synced
                        // Use this connection's WAL snapshot without taking SQLite's write lock
                        // or requesting a pooled reader from the writer queue.
                        try db.inTransaction(.deferred) {
                            try database.checkToolTransaction(db)
                            latest = try String.fetchOne(
                                db, sql: "SELECT value FROM setting WHERE key = ?", arguments: [deviceSaveKey])
                            current = try Self.synced(in: db)
                            return .commit
                        }
                        if latest == saveID { Self.writeDevice(device, suiteName: suiteName) }
                        return current
                    }.mapError(StoreErrors.knotError)
                }
                return (order, publication)
            }
            switch publication {
            case .success(let current):
                database.syncSettings.publish(current, order: order)
            case .failure(let error):
                database.syncSettings.publish(synced, order: order)
                throw error
            }
        } catch {
            throw StoreErrors.knotError(error)
        }
    }

    private func recordDeviceSave(_ id: String, in db: Database) throws {
        try database.syncTriggers.duringApply {
            try db.execute(
                sql: """
                    INSERT INTO setting (key, value) VALUES (?, ?)
                    ON CONFLICT (key) DO UPDATE SET value = excluded.value
                    """, arguments: [deviceSaveKey, id])
        }
        // Versions before the sync trigger gate can still be opened by fixtures.
        try db.execute(
            sql: "DELETE FROM change_log WHERE record_type = 'setting' AND record_id = ?",
            arguments: [deviceSaveKey])
    }

    // MARK: The synced settings

    /// The settings that sync, as the `setting` table holds them.
    struct Synced: Sendable {
        var appendWindow: AppendWindow
        var cleanupEnabled: Bool
        var englishVariant: EnglishVariant

        init(_ settings: Settings) {
            appendWindow = settings.appendWindow
            cleanupEnabled = settings.cleanupEnabled
            englishVariant = settings.englishVariant
        }

        func write(in db: Database) throws {
            let values: [(SettingKey, String)] = [
                (.appendWindow, String(appendWindow.minutes)), (.cleanupEnabled, cleanupEnabled ? "true" : "false"),
                (.englishVariant, englishVariant.rawValue),
            ]
            for (key, value) in values {
                try db.execute(
                    sql: """
                        INSERT INTO setting (key, value) VALUES (?, ?)
                        ON CONFLICT (key) DO UPDATE SET value = excluded.value
                        """, arguments: [key.rawValue, value])
            }
        }
    }

    static func synced(in db: Database) throws -> Synced {
        var settings = Synced(.defaults)
        let rows = try Row.fetchAll(db, sql: "SELECT key, value FROM setting")
        for row in rows {
            let value: String = row["value"]
            switch SettingKey(rawValue: row["key"]) {
            case .appendWindow:
                if let minutes = Int(value), let window = try? AppendWindow(minutes: minutes) {
                    settings.appendWindow = window
                }
            case .cleanupEnabled: settings.cleanupEnabled = value == "true"
            case .englishVariant: settings.englishVariant = EnglishVariant(rawValue: value)
            default: break
            }
        }
        return settings
    }

    /// The append window as the store holds it, which the record-a-capture transaction reads.
    static func appendWindow(in db: Database) throws -> AppendWindow {
        guard
            let text = try String.fetchOne(
                db, sql: "SELECT value FROM setting WHERE key = ?", arguments: [SettingKey.appendWindow.rawValue]),
            let minutes = Int(text), let window = try? AppendWindow(minutes: minutes)
        else { return .default }
        return window
    }

    // MARK: This device's settings

    private static func device(_ suiteName: String) -> Settings {
        var settings = Settings.defaults
        guard let defaults = UserDefaults(suiteName: suiteName) else { return settings }
        if defaults.object(forKey: SettingKey.syncEnabled.rawValue) != nil {
            settings.syncEnabled = defaults.bool(forKey: SettingKey.syncEnabled.rawValue)
        }
        if let data = defaults.data(forKey: SettingKey.hotkey.rawValue) {
            settings.hotkey = try? JSONDecoder().decode(Hotkey.self, from: data)
        }
        settings.launchAtLogin = defaults.bool(forKey: SettingKey.launchAtLogin.rawValue)
        settings.commandLineAccess = defaults.bool(forKey: SettingKey.commandLineAccess.rawValue)
        return settings
    }

    private static func writeDevice(_ settings: Settings, suiteName: String) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        if let sync = settings.syncEnabled {
            defaults.set(sync, forKey: SettingKey.syncEnabled.rawValue)
        } else {
            defaults.removeObject(forKey: SettingKey.syncEnabled.rawValue)
        }
        if let hotkey = settings.hotkey, let data = try? JSONEncoder().encode(hotkey) {
            defaults.set(data, forKey: SettingKey.hotkey.rawValue)
        } else {
            defaults.removeObject(forKey: SettingKey.hotkey.rawValue)
        }
        defaults.set(settings.launchAtLogin, forKey: SettingKey.launchAtLogin.rawValue)
        defaults.set(settings.commandLineAccess, forKey: SettingKey.commandLineAccess.rawValue)
    }

    private static func merge(_ synced: Synced, device: Settings) -> Settings {
        var settings = device
        settings.appendWindow = synced.appendWindow
        settings.cleanupEnabled = synced.cleanupEnabled
        settings.englishVariant = synced.englishVariant
        return settings
    }
}

/// Remembers the last committed snapshot so a subscriber added during a commit catches up.
final class SyncedSettingsChanges: Sendable {
    private struct State {
        var latest: StoreSettings.Synced?
        var observers: [UUID: @Sendable (StoreSettings.Synced) -> Void] = [:]
        var next = 0
        var pending: [Int: StoreSettings.Synced] = [:]
    }

    private let state = Mutex(State())
    // Reserve on the writer queue without acquiring the mutex that runs observers.
    private let publicationOrder = Mutex(0)

    func nextPublication() -> Int {
        publicationOrder.withLock { order in
            defer { order += 1 }
            return order
        }
    }

    func observe(_ observer: @escaping @Sendable (StoreSettings.Synced) -> Void) -> UUID {
        let id = UUID()
        state.withLock {
            $0.observers[id] = observer
            if let latest = $0.latest { observer(latest) }
        }
        return id
    }

    func remove(_ id: UUID) {
        _ = state.withLock { $0.observers.removeValue(forKey: id) }
    }

    func publish(_ synced: StoreSettings.Synced, order: Int) {
        state.withLock {
            $0.pending[order] = synced
            while let current = $0.pending.removeValue(forKey: $0.next) {
                $0.next += 1
                $0.latest = current
                for observer in $0.observers.values { observer(current) }
            }
        }
    }
}
