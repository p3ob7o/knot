import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Security
import Synchronization
import Testing

@testable import KnotStore

@Suite struct ProcessStoreTests {
    @Test func installIdentityContract() async throws {
        let thisInstall = makeIdentity()
        let another = makeIdentity()
        try await InstallIdentityContract.run(thisInstall: { thisInstall }, anotherInstall: { another })
        let locked = KeychainInstallIdentity(read: { (errSecInteractionNotAllowed, nil) }, add: { _ in errSecSuccess })
        await expectFailure(.deviceLocked) { try locked.installID() }
        let broken = KeychainInstallIdentity(read: { (errSecDecode, nil) }, add: { _ in errSecSuccess })
        await expectFailure(.unexpected) { try broken.installID() }
    }

    @Test func differentInstallResetsTokensAndRequiresConsent() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let locations = StoreLocations.testing(root: folders.make())
        let original = makeIdentity()
        let db = try StoreDatabase.open(locations: locations, role: .app, installIdentity: original)
        let notes = NoteRepository(database: db)
        let sync = SyncRepository(notes: notes)
        let generation = try await sync.transitionAccount(
            "synthetic-account", environment: .development, generation: sync.beginRun())
        try await sync.saveEngineState(Data([1, 2, 3]), generation: generation)
        let id: NoteID = SystemIDGenerator().make()
        try await notes.seed([
            NoteRecord(
                note: Note(id: id, createdAt: Captures.base), segments: [], storeID: db.storeID,
                generation: db.generation)
        ])
        try db.close()

        let destination = makeIdentity()
        let restored = try StoreDatabase.open(locations: locations, role: .app, installIdentity: destination)
        let restoredNotes = NoteRepository(database: restored)
        let again = SyncRepository(notes: restoredNotes)
        let resumed = try await again.beginRun()
        #expect(restored.deviceID != db.deviceID)
        #expect(try await restoredNotes.note(id) != nil)
        #expect(try await again.engineState(generation: resumed) == nil)
        #expect(try await again.question() == .restoredStore)
        await expectFailure(.cancelled) { try await again.saveEngineState(Data([4]), generation: generation) }
        try restored.close()
        let reopened = try StoreDatabase.open(locations: locations, role: .app, installIdentity: destination)
        #expect(reopened.deviceID == restored.deviceID)
    }

    private func makeIdentity() -> KeychainInstallIdentity {
        let item = Mutex<Data?>(nil)
        return KeychainInstallIdentity(
            read: { item.withLock { ($0 == nil ? errSecItemNotFound : errSecSuccess, $0) } },
            add: { candidate in
                item.withLock {
                    guard $0 == nil else { return errSecDuplicateItem }
                    $0 = candidate
                    return errSecSuccess
                }
            })
    }

    #if os(macOS)
        @Test func processNotifierContract() async throws {
            let id: StoreID = SystemIDGenerator().make()
            try await ProcessNotifierContract.run(
                poster: DarwinProcessNotifier(storeID: id), listener: DarwinProcessNotifier(storeID: id))
        }

        @Test("two-processes-recording-captures-at-once", .tags(.named))
        func twoProcessesRecordingCapturesAtOnce() async throws {
            let folders = TemporaryFolders()
            defer { folders.removeAll() }
            let root = folders.make()
            let began = Mutex(false)
            let hooks = StoreHooks(statements: { sql in
                if sql.uppercased().hasPrefix("BEGIN IMMEDIATE") { began.withLock { $0 = true } }
            })
            let database = try openStore(in: root, hooks: hooks)
            let notes = NoteRepository(database: database)
            _ = try await notes.cursor()
            let clock = FakeClock(Captures.base)
            let ids = SystemIDGenerator()
            let captures = Captures(clock: clock, ids: ids, device: database.deviceID)
            let first: CaptureID = ids.make()
            let host = try KillableHost([
                "second-writer", root.path, first.description, String(captures.at(0).timeIntervalSinceReferenceDate),
                "hold",
            ])
            defer { try? Data().write(to: root.appending(path: "release-writer")) }
            #expect(await host.waitFor("writing"), "Child output: \(host.text)")
            began.withLock { $0 = false }
            let second = captures.typed("Synthetic app capture", from: 1, to: 2)
            let writing = Task { try await notes.record(second) }
            let competing = await SuiteWait.until("the app's competing write", limit: .seconds(2)) {
                began.withLock { $0 }
            }
            #expect(competing)
            #expect(try await notes.capture(first) == nil, "The WAL reader never sees the uncommitted capture.")
            try Data().write(to: root.appending(path: "release-writer"))
            let received = try await writing.value
            #expect(await host.exitStatus() == 0, "Child output: \(host.text)")
            #expect(try await notes.capture(first)?.outcome == .stored)
            #expect(try await notes.openCaptures().isEmpty)
            #expect(try await notes.note(received.noteID)?.segments.count == 2)
            expectConsistent(database)
        }

        @Test("tool-dies-before-its-notification", .tags(.named))
        func toolDiesBeforeItsNotification() async throws {
            let folders = TemporaryFolders()
            defer { folders.removeAll() }
            let root = folders.make()
            let database = try openStore(in: root)
            let notifier = DarwinProcessNotifier(storeID: database.storeID)
            let notes = NoteRepository(database: database, notifier: notifier)
            let changes = notes.changeSignals()
            var iterator = changes.makeAsyncIterator()
            let before = try #require(await iterator.next())
            let id: CaptureID = SystemIDGenerator().make()
            let host = try KillableHost([
                "second-writer", root.path, id.description, String(Captures.base.timeIntervalSinceReferenceDate), "die",
            ])
            #expect(await host.waitFor("committed"))
            await host.kill()
            // The same activation the Mac app receives refreshes from the change counter.
            let after = await SuiteWait.value("the committed cursor", limit: .seconds(10)) {
                var reader = changes.makeAsyncIterator()
                let activation = Notification.Name("NSApplicationDidBecomeActiveNotification")
                NotificationCenter.default.post(name: activation, object: nil)
                return await reader.next()
            }
            #expect(after??.counter == before.counter + 1)
            #expect(try await notes.capture(id)?.outcome == .stored)
            expectConsistent(database)
        }
    #endif
}
