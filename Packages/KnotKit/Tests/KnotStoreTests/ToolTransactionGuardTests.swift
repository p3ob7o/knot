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
        _ = try await tool.assets.place(Data([1, 2, 3]), as: assetID, kind: .audio)
        _ = try await tool.notes.storeMetadata()

        if injected {
            access.withLock { $0 = false }
        } else {
            defaults.set(false, forKey: key)
        }
        try await expectNoteTransactionsRefused(.accessOff, by: tool.notes, capture: capture, app: app)
        await expectFailure(.accessOff) { try await tool.settings.load() }
        await expectFailure(.accessOff) { try await tool.settings.save(.defaults) }
        await expectFailure(.accessOff) { try await tool.assets.remove(assetID, kind: .audio) }
        #expect(try await tool.assets.find(assetID, kind: .audio) != nil)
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
        try await tool.assets.remove(assetID, kind: .audio)
    }

    @Test(arguments: [-1, 1])
    func checksCurrentSchemaOnAnOpenTool(versionChange: Int) async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let app = try openStore(in: folders.make())
        defer { try? app.close() }
        let tool = try StoreDatabase.open(locations: app.locations, role: .tool)
        defer { try? tool.close() }
        let notes = NoteRepository(database: tool)
        let originalVersion = try await notes.storeMetadata().schemaVersion
        try #require(originalVersion == StoreSchema.currentVersion)
        let version = originalVersion + versionChange

        try await app.pool.write { db in try db.execute(sql: "PRAGMA user_version = \(version)") }

        let error: KnotError = versionChange > 0 ? .storeNewerThanBuild : .storeOlderThanTool
        try await expectNoteTransactionsRefused(error, by: notes, capture: makeCapture(in: app), app: app)
    }

    @Test func checksAccessWhenTheWriterStartsItsTransaction() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let app = try openStore(in: folders.make())
        defer { try? app.close() }
        let access = Mutex(false)
        let hooks = StoreHooks(statements: { sql in
            if sql.hasPrefix("BEGIN IMMEDIATE") { access.withLock { $0 = false } }
        })
        let tool = try StoreDatabase.open(
            locations: app.locations, role: .tool, hooks: hooks, toolAccessCheck: { access.withLock { $0 } })
        defer { try? tool.close() }
        let notes = NoteRepository(database: tool)
        access.withLock { $0 = true }
        #expect(try await notes.storeMetadata().schemaVersion == StoreSchema.currentVersion)
        await expectFailure(.accessOff) { try await notes.record(makeCapture(in: app)) }
        #expect(try await captureCount(app) == 0)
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
