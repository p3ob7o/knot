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

    @Test func appIdentityWorksOnSimulatorAndLocalMacWithoutEntitlements() async throws {
        let signs = ProcessSigns(environment: [:], isSimulator: true)
        #expect(
            KeychainInstallIdentity.appService(bundleExtension: "app", identifier: "knot.dev", signs: signs)
                == "knot.dev.install")
        #expect(
            KeychainInstallIdentity.appService(
                bundleExtension: "app", identifier: "knot.dev",
                signs: ProcessSigns(environment: [:], processName: "xctest", isSimulator: true)) == nil)
        let unavailable = KeychainInstallIdentity(
            read: { (errSecMissingEntitlement, nil) }, add: { _ in errSecSuccess })
        #expect(try StoreDatabase.resolveInstall(unavailable, isMac: true) == nil)
        await expectFailure(.unexpected) { try StoreDatabase.resolveInstall(unavailable, isMac: false) }

        #if os(macOS)
            let folders = TemporaryFolders()
            defer { folders.removeAll() }
            let db = try StoreDatabase.open(
                locations: .testing(root: folders.make()), role: .app, installIdentity: unavailable)
            #expect(try db.installIdentity.installID() == db.deviceID.uuid)
            #expect(!db.didRotateDeviceID)
        #endif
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
        #expect(restored.didRotateDeviceID)
        #expect(try await restoredNotes.note(id) != nil)
        #expect(try await again.engineState(generation: resumed) == nil)
        #expect(try await again.question() == .restoredStore)
        await expectFailure(.cancelled) { try await again.saveEngineState(Data([4]), generation: generation) }
        try restored.close()
        let reopened = try StoreDatabase.open(locations: locations, role: .app, installIdentity: destination)
        #expect(reopened.deviceID == restored.deviceID)
        #expect(!reopened.didRotateDeviceID)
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
            try await ProcessNotifierContract.run(
                poster: DarwinProcessNotifier(), listener: DarwinProcessNotifier())
        }

        @Test func bootstrapNotifierIsWiredAndChangeSignalsHaveNoInitialValue() async throws {
            let folders = TemporaryFolders()
            defer { folders.removeAll() }
            let database = try openStore(in: folders.make())
            let opened = try OpenedStore(database: database, settingsSuite: folders.settingsSuite())
            let bootstrap = KnotStoreLive.wire(.unavailable, bundleExtension: "app")
            #expect(KnotStoreLive.wire(.unavailable, bundleExtension: "").notifier is UnavailableProcessNotifier)
            let wired = KnotStoreLive.wire(.unavailable, store: opened)
            #expect(bootstrap.notifier is DarwinProcessNotifier)
            try await ProcessNotifierContract.run(poster: bootstrap.notifier, listener: wired.notifier)
            let old = try await opened.notes.cursor()
            let changes = opened.notes.changeSignals()
            let start = Captures.base
            _ = try await opened.notes.record(
                NewCapture(
                    id: SystemIDGenerator().make(), kind: .typed,
                    origin: CaptureOrigin(source: .cli, surface: .commandLine),
                    launchID: SystemIDGenerator().make(), placement: .newNote,
                    startedAt: start, endedAt: start, body: .text("Synthetic change")))
            let first = await SuiteWait.value("first real change", limit: .seconds(10)) {
                var reader = changes.makeAsyncIterator()
                return await reader.next()
            }
            #expect(first??.counter == old.counter + 1)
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
            #expect(try await notes.capture(first) == nil, "The WAL reader never sees the uncommitted capture.")
            began.withLock { $0 = false }
            let second = captures.typed("Synthetic app capture", from: 1, to: 2)
            let writing = Task { try await notes.record(second) }
            let competing = await SuiteWait.until("the app's competing write", limit: .seconds(2)) {
                began.withLock { $0 }
            }
            #expect(competing)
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
            let notifier = DarwinProcessNotifier()
            let notes = NoteRepository(database: database, notifier: notifier)
            let before = try await notes.cursor()
            let changes = notes.changeSignals()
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
