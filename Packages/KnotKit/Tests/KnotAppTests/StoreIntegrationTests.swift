import Foundation
import KnotAudio
import KnotCapture
import KnotCore
import KnotFakes
import KnotStore
import KnotTestSupport
import Testing

@testable import KnotApp

@Suite struct StoreIntegrationTests {
    @Test func exportDownloadsMissingFilesEvenWhenMetadataSaysLocal() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileAssetStore(locations: .testing(root: root), layer: PosixFileLayer())
        let id = AssetID(uuid: UUID())
        let asset = Asset(
            id: id, segmentID: SegmentID(uuid: UUID()), kind: .audio, byteCount: 1,
            sha256: String(repeating: "a", count: 64), availability: .local)
        let fetcher = ExportFetchSpy()
        await ExportAttachmentLookup.downloadIfNeeded(asset, files: files, fetcher: fetcher)
        #expect(await fetcher.requests == [asset])
        _ = try await files.place(Data([7]), as: id, kind: .audio)
        await ExportAttachmentLookup.downloadIfNeeded(asset, files: files, fetcher: fetcher)
        #expect(await fetcher.requests == [asset])
    }

    @Test func exportLooksUpUnopenedAttachmentMetadataAndToleratesOffline() async throws {
        let id = AssetID(uuid: UUID())
        let asset = Asset(
            id: id, segmentID: SegmentID(uuid: UUID()), kind: .audio, byteCount: 4,
            sha256: String(repeating: "a", count: 64), availability: .remote)
        let clock = FakeClock()
        let ids = SeededIDGenerator(seed: 1, clock: clock)
        let notes = InMemoryNoteStore(clock: clock, ids: ids, deviceID: ids.make())
        let found = try await ExportAttachmentLookup.resolve(
            id, notes: notes,
            metadata: { requested in
                requested == id ? asset : nil
            })
        #expect(found == asset)
        let offline = try await ExportAttachmentLookup.resolve(
            id, notes: notes,
            metadata: { (_) throws(KnotError) in
                throw .syncTransient
            })
        #expect(offline == nil)
    }

    @Test func appGroupSettingsKeepLaunchStateLocal() throws {
        let fixture = Fixture()
        let group = fixture.suite
        var configuration = fixture.resolveConfiguration(info: ["KnotSyncAvailable": "YES", "KnotAppGroup": group])
        #expect(configuration.settingsSuite == group)

        let composition = fixture.compose(configuration: configuration)
        defer { fixture.remove(composition) }
        try #require(composition.locations != nil)
        #expect(composition.launchStateSuite.hasPrefix("\(fixture.bundleID).v1.device.store."))
        #expect(composition.launchStateSuite.split(separator: ".").last?.count == 16)

        configuration.appGroup = .present(container: nil)
        let withoutStore = fixture.compose(configuration: configuration)
        defer { fixture.remove(withoutStore) }
        #expect(withoutStore.locationsError == .groupContainerMissing)
        #expect(withoutStore.launchStateSuite == "\(fixture.bundleID).v1.device.store.none")
    }

    @Test(arguments: [
        ["KnotSyncAvailable": "NO", "KnotAppGroup": "group.example.knot"],
        ["KnotSyncAvailable": "YES"],
    ])
    func buildsWithoutAnAppGroupUseLocalSettings(info: [String: String]) {
        let fixture = Fixture()
        let configuration = fixture.resolveConfiguration(info: info)
        #expect(configuration.settingsSuite == "\(fixture.bundleID).v1.device")
    }

    #if DEBUG
        @Test func temporaryStoreUsesIsolatedStorage() throws {
            let fixture = Fixture()
            let name = fixture.suite
            let temporaryContainer = FileManager.default.temporaryDirectory
                .appending(path: "KnotTemporaryStore", directoryHint: .isDirectory)
                .appending(path: name, directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: temporaryContainer) }
            let info = [
                "KnotSyncAvailable": "YES", "KnotAppGroup": fixture.suite, "KnotCloudContainer": "iCloud.test.knot",
            ]
            let normal = fixture.resolveConfiguration(info: info)
            #expect(normal.appGroup == .present(container: fixture.groupContainer))
            #expect(normal.syncContainerIdentifier == "iCloud.test.knot")
            let configuration = fixture.resolveConfiguration(
                info: info, arguments: [LiveConfiguration.temporaryStoreArgument, name])
            let prefix = "\(fixture.bundleID).v1.temporary.\(name)"
            #expect(configuration.settingsSuite == prefix)
            try #require(configuration.appContainer == temporaryContainer)
            #expect(configuration.appGroup == .absent)
            #expect(configuration.syncContainerIdentifier == nil)

            let composition = fixture.compose(configuration: configuration)
            defer { fixture.remove(composition) }
            let locations = try #require(composition.locations)
            #expect(!locations.hasAppGroup)
            #expect(composition.environment.sync is UnavailableSyncEngine)
            let base =
                configuration.platform == .macOS
                ? temporaryContainer.appending(path: "test", directoryHint: .isDirectory) : temporaryContainer
            let root = base.appending(path: StoreLocations.rootFolderName, directoryHint: .isDirectory)
            #expect(locations.storeRoot == root)
            #expect(locations.sharedRoot == root)
            #expect(composition.launchStateSuite.hasPrefix("\(prefix).store."))
        }
    #endif

    @Test func toolReadsCommandLineAccessSavedByTheApp() async throws {
        let fixture = Fixture()
        let configuration = fixture.resolveConfiguration(
            info: ["KnotSyncAvailable": "YES", "KnotAppGroup": fixture.suite])
        #expect(configuration.settingsSuite == fixture.suite)
        let composition = fixture.compose(configuration: configuration, identity: FakeInstallIdentity())
        defer { fixture.remove(composition) }
        let report = await composition.runLaunchSequence()
        try #require(report.outcome(of: .openStore) == .done)

        let settings = composition.environment.settings
        var access = try await settings.load()
        #expect(!access.commandLineAccess)
        access.commandLineAccess = true
        try await settings.save(access)

        let tool = try OpenedStore.open(
            locations: #require(composition.locations), role: .tool, settingsSuite: fixture.defaultsSuite(fixture.suite)
        )
        defer { try? tool.database.close() }
        #expect(try await tool.settings.load().commandLineAccess)
    }

    @Test func queriesReportGateErrors() async throws {
        let gate = StoreGate()
        let notes = GatedNoteStore(gate: gate, timings: SignpostTimings())
        await expectQueryErrors(.storeNotOpen, from: notes)

        gate.fail(.storeDamaged)
        await expectQueryErrors(.storeDamaged, from: notes)

        _ = try gate.closeForRestore()
        await expectQueryErrors(.storeNotOpen, from: notes)
    }

    @Test func queriesReachTheOpenedNotePort() async throws {
        let fixture = Fixture()
        let composition = fixture.compose()
        defer { fixture.remove(composition) }
        let locations = try #require(composition.locations)
        let opened = try OpenedStore.open(
            locations: locations, role: .app, settingsSuite: composition.configuration.settingsSuite)
        let ids = SystemIDGenerator()
        let store = InMemoryNoteStore(clock: SystemWallClock(), ids: ids, deviceID: opened.database.deviceID)
        let origin = CaptureOrigin(source: .device(opened.database.deviceID), surface: .app)
        let now = Date()
        let receipt = try await store.record(
            NewCapture(
                id: ids.make(), kind: .typed, origin: origin, launchID: composition.launchID, placement: .newNote,
                startedAt: now, endedAt: now, body: .text("Synthetic lookup target"), revision: 1))
        let segmentID = try #require(receipt.segmentIDs.first)

        // SQLite uses the protocol defaults for these queries at this revision.
        composition.gate.open(.init(opened: opened, notes: store))
        let notes = composition.environment.notes
        let request = AppendRequest(startedAt: now, source: .cli)
        let metadata = try await store.storeMetadata()
        #expect(try await notes.storeMetadata() == metadata)
        #expect(
            try await notes.findNote(endingWith: String(receipt.noteID.description.suffix(8)))
                == .unique(receipt.noteID))
        #expect(try await notes.findSegment(endingWith: String(segmentID.description.suffix(8))) == .unique(segmentID))
        let forecast = try await store.predictPlacementForecast(request, kind: .typed, surface: .commandLine)
        #expect(try await notes.predictPlacementForecast(request, kind: .typed, surface: .commandLine) == forecast)
    }

    #if os(macOS)
        @Test func liveEnvironmentUsesTheOpenedNotifier() async throws {
            let fixture = Fixture()
            let composition = fixture.compose()
            defer { fixture.remove(composition) }
            let notifier = try #require(composition.environment.notifier as? GatedProcessNotifier)
            let report = await composition.runLaunchSequence()
            try #require(report.outcome(of: .openStore) == .done)
            let ports = try composition.gate.ports()
            #expect(!notifier.isUnavailable)
            #expect(ports.notifier is DarwinProcessNotifier)
            try await ProcessNotifierContract.run(poster: ports.notifier, listener: notifier)
        }
    #endif

    @Test func cancellingPreOpenNotifierReleasesTheGate() async {
        let gate = cancelledNotifierGate()
        defer { gate.value?.fail(.storeDamaged) }
        #expect(await SuiteWait.until("the cancelled notifier to release the opening gate") { gate.value == nil })
    }

    @Test func preOpenNotifierEndsWhenOpeningFails() async {
        let gate = StoreGate()
        let notifier = GatedProcessNotifier(gate: gate, bootstrap: UnavailableProcessNotifier())
        let stream = notifier.storeChanges()
        gate.fail(.storeDamaged)
        await expectNoNotices(stream)
    }

    @Test func notifierEndsAfterStoreClosesForRestore() async throws {
        let fixture = Fixture()
        let composition = fixture.compose()
        defer { fixture.remove(composition) }
        let report = await composition.runLaunchSequence()
        try #require(report.outcome(of: .openStore) == .done)
        let ports = try #require(try composition.gate.closeForRestore())
        defer { try? ports.opened.database.close() }
        let notifier = GatedProcessNotifier(gate: composition.gate, bootstrap: UnavailableProcessNotifier())
        await expectNoNotices(notifier.storeChanges())
    }

    private struct WeakGate: Sendable {
        weak var value: StoreGate?
    }

    private func cancelledNotifierGate() -> WeakGate {
        let gate = StoreGate()
        let notifier = GatedProcessNotifier(gate: gate, bootstrap: UnavailableProcessNotifier())
        let stream = notifier.storeChanges()
        let consumer = Task.immediate {
            for await _ in stream {}
        }
        consumer.cancel()
        return WeakGate(value: gate)
    }

    private func expectNoNotices(_ stream: AsyncStream<Void>) async {
        let ended = await SuiteWait.value("the process notice stream to end") {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() == nil
        }
        #expect(ended == true)
    }

    @Test func adoptsRotatedDeviceIDAndProcessesOnlyThisDevicesJobs() async throws {
        let fixture = Fixture()
        let identity = FakeInstallIdentity()
        let transcriber = ScriptedTranscriber()
        transcriber.scriptUnscriptedFiles(pieces: ScriptedTranscriber.defaultScript)
        let composition = fixture.compose(transcriber: transcriber, identity: identity)
        defer { fixture.remove(composition) }
        let app = AppComposition(
            environment: composition.environment, live: composition, context: composition.uiContext)
        let originalID = composition.deviceID
        let original = try OpenedStore.open(
            locations: #require(composition.locations), role: .app,
            settingsSuite: composition.configuration.settingsSuite,
            creation: StoreCreation(deviceID: originalID), installIdentity: identity)
        let oldSegment = try await recordSyntheticVoice(in: original)
        let oldJob = JobID.transcribe(of: oldSegment)
        var running = try #require(try await original.notes.jobs(for: oldSegment).first { $0.id == oldJob })
        running.state = .running
        let oldRunningJob = try await original.notes.saveJob(running)
        try original.database.close()
        identity.moveToAnotherDevice()

        let jobs = app.environment.queue.jobs()
        let report = await composition.runLaunchSequence()
        try #require(report.outcome(of: .recovery) == .done)
        #expect(report.outcome(of: .resumeJobs) == .failed(KnotError.revisionStale.code))
        let ports = try composition.gate.ports()
        let rotatedID = ports.opened.database.deviceID
        #expect(ports.opened.database.didRotateDeviceID)
        #expect(rotatedID != originalID)
        #expect(composition.deviceID == rotatedID)
        #expect(app.context.thisDevice == rotatedID)
        let persisted = DeviceIdentity(storage: fixture.launchState(composition.launchStateSuite))
        #expect(persisted.current(ids: SystemIDGenerator()) == rotatedID)

        let newSegment = try await recordSyntheticVoice(in: ports.opened)
        #expect(try await ports.notes.segment(newSegment)?.segment.processingOwner == rotatedID)
        let drained = await app.environment.queue.drain(using: StraightThroughRunner()) { _ in }
        #expect(drained == .idle)
        let newJob = JobID.transcribe(of: newSegment)
        #expect(try await ports.notes.jobs(for: oldSegment).first { $0.id == oldJob } == oldRunningJob)
        #expect(try await ports.notes.jobs(for: newSegment).first { $0.id == newJob }?.state == .done)
        let observed = await SuiteWait.value("the prelaunch job stream to report completion") {
            for await job in jobs where job.id == newJob && job.state == .done { return true }
            return false
        }
        #expect(observed == true)
    }

    private func expectQueryErrors(_ error: KnotError, from notes: any NoteStore) async {
        let request = AppendRequest(startedAt: Date(), source: .cli)
        await #expect(throws: error) { try await notes.storeMetadata() }
        await #expect(throws: error) { try await notes.findNote(endingWith: "abcd1234") }
        await #expect(throws: error) { try await notes.findSegment(endingWith: "abcd1234") }
        await #expect(throws: error) {
            try await notes.predictPlacementForecast(request, kind: .typed, surface: .commandLine)
        }
    }

    private func recordSyntheticVoice(in store: OpenedStore) async throws -> SegmentID {
        let ids = SystemIDGenerator()
        let id: CaptureID = ids.make()
        let segment = SegmentID(id)
        let assetID = AssetID(id)
        let file = try await store.assets.place(Data(repeating: 7, count: 4096), as: assetID, kind: .audio)
        let asset = Asset(id: assetID, segmentID: segment, kind: .audio, byteCount: file.byteCount, sha256: file.sha256)
        let now = Date()
        _ = try await store.notes.record(
            NewCapture(
                id: id, kind: .voice, origin: CaptureOrigin(source: .device(store.database.deviceID), surface: .app),
                launchID: ids.make(), placement: .newNote, startedAt: now.addingTimeInterval(-5), endedAt: now,
                body: .file(asset, duration: .seconds(5)), revision: 1))
        return segment
    }

    private struct Fixture: Sendable {
        let suite = "knot.app-tests.\(UUID().uuidString)"
        var bundleID: String { "\(suite).bundle" }
        var folder: URL { FileManager.default.temporaryDirectory.appending(path: suite) }
        var groupContainer: URL { folder.appending(path: "group", directoryHint: .isDirectory) }

        // CFPreferences accepts a file path as a suite name on macOS. Keeping its files
        // under the fixture also contains any writes that the preferences daemon delays.
        func defaultsSuite(_ domain: String) -> String {
            #if os(macOS)
                folder.appending(path: domain, directoryHint: .notDirectory).path
            #else
                domain
            #endif
        }

        func launchState(_ domain: String) -> DefaultsLaunchState {
            DefaultsLaunchState(suiteName: defaultsSuite(domain))
        }

        func resolveConfiguration(info: [String: String], arguments: [String] = []) -> LiveConfiguration {
            var configuration = LiveConfiguration.current(
                info: info, bundleID: bundleID, arguments: arguments, environment: ["KNOT_AGENT": "1"],
                groupContainerURL: { _ in groupContainer })
            if arguments.isEmpty {
                configuration.appContainer = folder
            }
            configuration.devStoreFolder = "test"
            return configuration
        }

        func compose(
            configuration: LiveConfiguration? = nil,
            transcriber: any Transcriber = ScriptedTranscriber(), identity: (any InstallIdentity)? = nil
        ) -> LiveComposition {
            var configuration =
                configuration
                ?? LiveConfiguration(
                    flavour: .dev, platform: .macOS, appContainer: folder, appGroup: .absent, devStoreFolder: "test",
                    environment: ["KNOT_AGENT": "1"], milestoneLevel: nil, settingsSuite: suite,
                    build: BuildInfo(version: "0.3.0", build: "1", flavour: .dev, milestoneLevel: nil))
            configuration.settingsSuite = defaultsSuite(configuration.settingsSuite)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return LiveComposition(
                configuration: configuration,
                seams: .init(
                    input: InjectedAudio(), transcriber: transcriber, installSpeechModel: false,
                    launchState: { launchState($0) },
                    cleaner: ScriptedCleaner(), installIdentity: identity))
        }

        func remove(_ composition: LiveComposition) {
            try? composition.gate.ports().opened.database.close()
            let settingsSuite = composition.configuration.settingsSuite
            UserDefaults().removePersistentDomain(forName: settingsSuite)
            UserDefaults().removePersistentDomain(forName: defaultsSuite(composition.launchStateSuite))
            try? FileManager.default.removeItem(at: folder)
            #if os(macOS)
                let preferences = FileManager.default.homeDirectoryForCurrentUser.appending(
                    path: "Library/Preferences", directoryHint: .isDirectory)
                let prefix = "\(composition.configuration.launchStateSuitePrefix).store."
                let settingsFile = "\(URL(fileURLWithPath: settingsSuite).lastPathComponent).plist"
                let files = (try? FileManager.default.contentsOfDirectory(atPath: preferences.path)) ?? []
                for file in files where file == settingsFile || (file.hasPrefix(prefix) && file.hasSuffix(".plist")) {
                    UserDefaults().removePersistentDomain(forName: String(file.dropLast(".plist".count)))
                    try? FileManager.default.removeItem(at: preferences.appending(path: file))
                }
            #endif
        }
    }
}

private actor ExportFetchSpy: AssetFetcher {
    private(set) var requests: [Asset] = []

    func fetch(_ asset: Asset, progress: @escaping @Sendable (Double) -> Void) async throws(KnotError) -> Asset {
        requests.append(asset)
        return asset
    }
}
