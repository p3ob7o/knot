import Foundation
import GRDB
import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotStore

@Suite struct ToolTransactionGuardTests {
    @Test(arguments: [false, true])
    func checksCurrentAccessOnAnOpenTool(injected: Bool) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let app = try openStore(in: folders.make())
        defer { try? app.close() }
        let appNotes = NoteRepository(database: app)
        let suite = folders.settingsSuite()
        let key = SettingKey.commandLineAccess.rawValue
        let defaults = try #require(UserDefaults(suiteName: suite))
        let access = Mutex(true)
        let check: (@Sendable () -> Bool)?
        if injected {
            check = { access.withLock { $0 } }
        } else {
            defaults.set(true, forKey: key)
            check = nil
        }
        let tool = try OpenedStore.open(
            locations: app.locations, role: .tool, settingsSuite: suite, toolAccessCheck: check)
        defer { try? tool.database.close() }
        let capture = makeCapture(in: app)
        let assetID: AssetID = app.ids.make()
        let bytes = Data([1, 2, 3])
        let file = try await tool.assets.place(bytes, as: assetID, kind: .audio)
        let asset = Asset(
            id: assetID, segmentID: app.ids.make(), kind: .audio, byteCount: file.byteCount, sha256: file.sha256)
        let placeID: AssetID = app.ids.make()
        let moveID: AssetID = app.ids.make()
        let source = folders.make("source").appending(path: "asset.m4a")
        try bytes.write(to: source)
        let daily = try tool.database.makeDailyCopy()
        var existingWatcher = tool.settings.changes().makeAsyncIterator()
        #expect(await existingWatcher.next() != nil)
        let buffered = tool.settings.changes()
        _ = try await tool.notes.storeMetadata()

        if injected {
            access.withLock { $0 = false }
        } else {
            defaults.set(false, forKey: key)
        }
        try await expectNoteTransactionsRefused(.accessOff, by: tool.notes, capture: capture, app: app)
        var bufferedWatcher = buffered.makeAsyncIterator()
        #expect(await bufferedWatcher.next() == nil)
        await expectFailure(.accessOff) { try await tool.settings.load() }
        await expectFailure(.accessOff) { try await tool.settings.save(.defaults) }
        var refusedWatcher = tool.settings.changes().makeAsyncIterator()
        #expect(await refusedWatcher.next() == nil)
        let notifications = tool.database.syncSettings
        notifications.publish(StoreSettings.Synced(.defaults), order: notifications.nextPublication())
        #expect(await existingWatcher.next() == nil)
        await expectFailure(.accessOff) { try await tool.assets.find(assetID, kind: .audio) }
        await expectFailure(.accessOff) { try await tool.assets.verify(assetID, kind: .audio, sha256: file.sha256) }
        await expectFailure(.accessOff) { try await tool.assets.place(bytes, as: placeID, kind: .audio) }
        await expectFailure(.accessOff) { try await tool.assets.move(source, as: moveID, kind: .audio) }
        await expectFailure(.accessOff) { try await tool.fetcher.fetch(asset) { _ in } }
        await expectFailure(.accessOff) { try await tool.assets.remove(assetID, kind: .audio) }
        let appAssets = AssetRepository(locations: app.locations, database: app)
        #expect(try await appAssets.find(assetID, kind: .audio) == file)
        #expect(try await appAssets.find(placeID, kind: .audio) == nil)
        #expect(try await appAssets.find(moveID, kind: .audio) == nil)
        #expect(FileManager.default.fileExists(atPath: source.path))
        await expectFailure(.accessOff) { try tool.database.makeDailyCopy() }
        #expect(FileManager.default.fileExists(atPath: daily.path))
        await expectFailure(.accessOff) { try tool.database.dailyCounts() }
        await expectFailure(.accessOff) { try tool.database.consistencyProblems() }
        let copy = folders.make("export").appending(path: "copy.sqlite")
        await expectFailure(.accessOff) { try tool.database.writeCopy(to: copy) }
        #expect(!FileManager.default.fileExists(atPath: copy.path))

        if injected {
            access.withLock { $0 = true }
        } else {
            defaults.set(true, forKey: key)
        }
        let receipt = try await tool.notes.record(capture)
        #expect(try await tool.notes.note(receipt.noteID) != nil)
        #expect(try await appNotes.note(receipt.noteID) != nil)
        #expect(try await tool.assets.find(assetID, kind: .audio) == file)
        try await tool.assets.verify(assetID, kind: .audio, sha256: file.sha256)
        _ = try await tool.assets.place(bytes, as: placeID, kind: .audio)
        _ = try await tool.assets.move(source, as: moveID, kind: .audio)
        #expect(try await tool.fetcher.fetch(asset) { _ in } == asset)
        #expect(try tool.database.makeDailyCopy() == daily)
        var restoredWatcher = tool.settings.changes().makeAsyncIterator()
        #expect(await restoredWatcher.next() != nil)
        try await tool.assets.remove(assetID, kind: .audio)
    }

    @Test func openingChecksConsentBeforeReadingMetadata() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let app = try openStore(in: folders.make())
        defer { try? app.close() }
        let suite = folders.settingsSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: SettingKey.commandLineAccess.rawValue)
        let statements = QueryPlanTests.Statements()
        let hooks = StoreHooks(statements: { statements.add($0) })

        await expectFailure(.accessOff) {
            try StoreDatabase.open(locations: app.locations, role: .tool, hooks: hooks)
        }
        await expectFailure(.accessOff) {
            try OpenedStore.open(locations: app.locations, role: .tool, settingsSuite: suite, hooks: hooks)
        }
        #expect(!statements.all.contains { $0.lowercased().contains("store_meta") })
    }

    @Test(arguments: [-1, 1])
    func checksCurrentSchemaOnAnOpenTool(versionChange: Int) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let app = try openStore(in: folders.make())
        defer { try? app.close() }
        let tool = try StoreDatabase.open(locations: app.locations, role: .tool, toolAccessCheck: { true })
        defer { try? tool.close() }
        let notes = NoteRepository(database: tool)
        let originalVersion = try await notes.storeMetadata().schemaVersion
        try #require(originalVersion == StoreSchema.currentVersion)
        let version = originalVersion + versionChange

        try await app.pool.write { db in try db.execute(sql: "PRAGMA user_version = \(version)") }

        let error: KnotError = versionChange > 0 ? .storeNewerThanBuild : .storeOlderThanTool
        try await expectNoteTransactionsRefused(error, by: notes, capture: makeCapture(in: app), app: app)
        await expectFailure(error) {
            try StoreDatabase.open(locations: app.locations, role: .tool, toolAccessCheck: { true })
        }
    }

    @Test func checksAccessWhenTheWriterStartsItsTransaction() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let app = try openStore(in: folders.make())
        defer { try? app.close() }
        let access = Mutex(true)
        let hooks = StoreHooks(statements: { sql in
            if sql.hasPrefix("BEGIN IMMEDIATE") { access.withLock { $0 = false } }
        })
        let tool = try StoreDatabase.open(
            locations: app.locations, role: .tool, hooks: hooks, toolAccessCheck: { access.withLock { $0 } })
        defer { try? tool.close() }
        let notes = NoteRepository(database: tool)
        #expect(try await notes.storeMetadata().schemaVersion == StoreSchema.currentVersion)
        await expectFailure(.accessOff) { try await notes.record(makeCapture(in: app)) }
        #expect(try await captureCount(app) == 0)
    }

    @Test func settingsOrdersGrantsAndRevocationsAcrossWriters() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let suite = folders.settingsSuite()
        let key = SettingKey.commandLineAccess.rawValue
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: key)
        let accessAtCommit = Mutex<[Bool]>([])
        let hooks = StoreHooks(statements: { sql in
            if sql == "COMMIT TRANSACTION" {
                accessAtCommit.withLock {
                    $0.append(UserDefaults(suiteName: suite)?.bool(forKey: key) == true)
                }
            }
        })
        let app = try OpenedStore.open(
            locations: .testing(root: folders.make()), role: .app, settingsSuite: suite,
            hooks: hooks)
        defer { try? app.database.close() }
        let other = try OpenedStore.open(
            locations: app.database.locations, role: .app, settingsSuite: suite, hooks: hooks)
        defer { try? other.database.close() }
        accessAtCommit.withLock { $0.removeAll() }

        var enabled = Settings.defaults
        enabled.commandLineAccess = true
        let granted = enabled
        let gate = Gate()
        try await app.database.pool.writeWithoutTransaction { db in
            db.afterNextTransaction { _ in gate.stop() }
        }
        // Pause the granting handle after SQLite unlocks, ahead of its settings callback.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await app.settings.save(granted) }
            do {
                defer { gate.release() }
                try #require(await gate.untilReached())
                #expect(accessAtCommit.withLock { $0 } == [false])
                try await other.settings.save(.defaults)
                #expect(!defaults.bool(forKey: key))
            }
            try await group.waitForAll()
        }
        // The trace also sees WAL read commits. Consent stays off through both saves.
        #expect(accessAtCommit.withLock { $0.allSatisfy { !$0 } })
        #expect(!defaults.bool(forKey: key))
        await expectFailure(.accessOff) {
            try OpenedStore.open(locations: app.database.locations, role: .tool, settingsSuite: suite)
        }
        var updates = other.settings.changes().makeAsyncIterator()
        #expect(await updates.next()?.commandLineAccess == false)
        try await other.settings.save(granted)
        #expect(defaults.bool(forKey: key))
        #expect(await updates.next()?.commandLineAccess == true)
        let queuedSettings = try await other.database.pool.read { db in
            try String.fetchAll(db, sql: "SELECT record_id FROM change_log WHERE record_type = 'setting'")
        }
        #expect(queuedSettings.allSatisfy { SettingKey(rawValue: $0)?.scope == .synced })
    }

    @Test func failedSettingsCommitDoesNotGrantToolAccess() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let suite = folders.settingsSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        let key = SettingKey.commandLineAccess.rawValue
        defaults.set(false, forKey: key)
        let app = try OpenedStore.open(locations: .testing(root: folders.make()), role: .app, settingsSuite: suite)
        defer { try? app.database.close() }
        let initial = try await app.settings.load()
        try await app.database.pool.writeWithoutTransaction { db in
            db.add(transactionObserver: RefuseCommit(), extent: .nextTransaction)
        }
        var enabled = initial
        enabled.commandLineAccess = true
        enabled.cleanupEnabled.toggle()

        await expectFailure(.diskFull) { try await app.settings.save(enabled) }
        #expect(!defaults.bool(forKey: key))
        #expect(try await app.settings.load() == initial)
        await expectFailure(.accessOff) {
            try OpenedStore.open(locations: app.database.locations, role: .tool, settingsSuite: suite)
        }
    }

    @Test func committedSettingsPublishWhileAnotherWriterHoldsTheLock() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let suite = folders.settingsSuite()
        let app = try OpenedStore.open(locations: .testing(root: folders.make()), role: .app, settingsSuite: suite)
        defer { try? app.database.close() }
        let other = try StoreDatabase.open(locations: app.database.locations, role: .app)
        defer { try? other.close() }
        let afterCommit = Gate()
        let writerLocked = Gate()
        try await app.database.pool.writeWithoutTransaction { db in
            // A second BEGIN IMMEDIATE would fail immediately in this test.
            try db.execute(sql: "PRAGMA busy_timeout = 0")
            db.afterNextTransaction { _ in afterCommit.stop() }
        }
        var updates = app.settings.changes().makeAsyncIterator()
        var settings = try #require(await updates.next())
        settings.commandLineAccess = true
        settings.cleanupEnabled.toggle()
        let saved = settings

        try await withThrowingTaskGroup(of: Void.self) { group in
            defer {
                afterCommit.release()
                writerLocked.release()
            }
            group.addTask { try await app.settings.save(saved) }
            try #require(await afterCommit.untilReached())
            group.addTask {
                try await other.pool.writeWithoutTransaction { db in
                    try db.inTransaction(.immediate) {
                        writerLocked.stop()
                        return .rollback
                    }
                }
            }
            try #require(await writerLocked.untilReached())
            afterCommit.release()
            // The only task that can finish before the writer is released is the save.
            _ = try await group.next()
            #expect(try await app.settings.load() == saved)
            #expect(await updates.next() == saved)
        }
    }

    @Test func failedSettingsSnapshotReportsErrorAndPublishesCommittedSettings() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let app = try openStore(in: folders.make())
        defer { try? app.close() }
        let suite = folders.settingsSuite()
        let defaults = try #require(UserDefaults(suiteName: suite))
        let access = Mutex(true)
        let tool = try OpenedStore.open(
            locations: app.locations, role: .tool, settingsSuite: suite,
            toolAccessCheck: { access.withLock { $0 } })
        defer { try? tool.database.close() }
        let appSettings = try StoreSettings(database: app, suiteName: suite)
        let initial = try await appSettings.load()
        let changes = Mutex<[Bool]>([])
        let observer = tool.database.syncSettings.observe { settings in
            changes.withLock { $0.append(settings.cleanupEnabled) }
        }
        defer { tool.database.syncSettings.remove(observer) }
        try await tool.database.pool.writeWithoutTransaction { db in
            db.afterNextTransaction { _ in access.withLock { $0 = false } }
        }
        var enabled = initial
        enabled.commandLineAccess = true
        enabled.cleanupEnabled.toggle()

        await expectFailure(.accessOff) { try await tool.settings.save(enabled) }
        #expect(!defaults.bool(forKey: SettingKey.commandLineAccess.rawValue))
        #expect(try await appSettings.load().cleanupEnabled == enabled.cleanupEnabled)
        #expect(changes.withLock { $0 } == [enabled.cleanupEnabled])
    }

    @Test func settingsNotificationsKeepWriterOrder() {
        let notifications = SyncedSettingsChanges()
        let received = Mutex<[Bool]>([])
        let observer = notifications.observe { settings in
            received.withLock { $0.append(settings.cleanupEnabled) }
        }
        defer { notifications.remove(observer) }
        let first = notifications.nextPublication()
        let second = notifications.nextPublication()
        var settings = Settings.defaults
        settings.cleanupEnabled = true
        notifications.publish(StoreSettings.Synced(settings), order: second)
        #expect(received.withLock { $0.isEmpty })
        settings.cleanupEnabled = false
        notifications.publish(StoreSettings.Synced(settings), order: first)
        #expect(received.withLock { $0 } == [false, true])
    }

    private final class RefuseCommit: TransactionObserver {
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
        func databaseDidChange(with event: DatabaseEvent) {}
        func databaseWillCommit() throws { throw KnotError.diskFull }
        func databaseDidCommit(_ db: Database) {}
        func databaseDidRollback(_ db: Database) {}
    }

    @Test func appIgnoresToolAccessWithoutReadingTheSchemaVersion() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let suite = folders.settingsSuite()
        UserDefaults(suiteName: suite)?.set(false, forKey: SettingKey.commandLineAccess.rawValue)
        let statements = QueryPlanTests.Statements()
        let app = try OpenedStore.open(
            locations: .testing(root: folders.make()), role: .app, settingsSuite: suite,
            hooks: StoreHooks(statements: { statements.add($0) }),
            toolAccessCheck: {
                Issue.record("The app called the tool access check.")
                return false
            })
        defer { try? app.database.close() }
        statements.clear()

        #expect(try await app.settings.load().commandLineAccess == false)
        let receipt = try await app.notes.record(makeCapture(in: app.database))
        #expect(try await app.notes.note(receipt.noteID) != nil)
        #expect(!statements.all.contains { $0.lowercased().contains("user_version") })
    }

    private func expectNoteTransactionsRefused(
        _ error: KnotError, by notes: NoteRepository, capture: NewCapture, app: StoreDatabase
    ) async throws {
        await expectFailure(error) { try await notes.record(capture) }
        await expectFailure(error) { try await notes.stream(after: nil, limit: 10) }
        await expectFailure(error) { try await notes.changes(after: nil, limit: 10) }
        await expectFailure(error) { try await notes.storeMetadata() }
        #expect(try await captureCount(app) == 0)
        #expect(try await noteCount(app) == 0)
    }

    private func makeCapture(in database: StoreDatabase) -> NewCapture {
        Captures(clock: FakeClock(Captures.base), ids: database.ids, device: database.deviceID)
            .tool("Synthetic capture", at: 0)
    }
}
