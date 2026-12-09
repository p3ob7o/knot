import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotLink

@Suite struct LiveLinkTests {
    struct ErrorCase: Sendable {
        let domain: String
        let code: Int
        let failure: LinkFailure

        init(_ code: Int, _ failure: LinkFailure, domain: String = "WCErrorDomain") {
            self.domain = domain
            self.code = code
            self.failure = failure
        }
    }

    @Test(arguments: [
        ErrorCase(7001, .deliveryFailed), ErrorCase(7002, .deliveryFailed), ErrorCase(7003, .deliveryFailed),
        ErrorCase(7004, .linkNotReady), ErrorCase(7005, .counterpartMissing), ErrorCase(7006, .counterpartMissing),
        ErrorCase(7007, .deliveryFailed), ErrorCase(7008, .deliveryFailed), ErrorCase(7009, .deliveryFailed),
        ErrorCase(7010, .deliveryFailed), ErrorCase(7011, .deliveryFailed), ErrorCase(7012, .deliveryFailed),
        ErrorCase(7013, .outboxFileMissing), ErrorCase(7014, .deliveryFailed), ErrorCase(7015, .counterpartFull),
        ErrorCase(7016, .linkNotReady), ErrorCase(7017, .deliveryFailed), ErrorCase(7018, .counterpartMissing),
        ErrorCase(7019, .deliveryFailed), ErrorCase(7999, .deliveryFailed),
        ErrorCase(4097, .deliveryFailed, domain: NSCocoaErrorDomain),
        ErrorCase(7013, .deliveryFailed, domain: "UnclassifiedTransport"),
    ])
    func mapsTransportErrors(_ example: ErrorCase) {
        #expect(
            LinkPayload.failure(domain: example.domain, watchDomain: "WCErrorDomain", code: example.code)
                == example.failure)
    }

    @Test(arguments: [true, false])
    func contextContainsOnlyTheWindowAndOptionalAnchor(_ hasAnchor: Bool) throws {
        let date = hasAnchor ? Date(timeIntervalSinceReferenceDate: 25) : nil
        let context = LinkContext(joinableCaptureEndedAt: date, window: .default)
        let encoded = LinkPayload.context(context)
        let keys: Set<String> = hasAnchor ? ["windowSeconds", "joinableCaptureEndedAt"] : ["windowSeconds"]
        #expect(Set(encoded.keys) == keys)
        #expect(encoded["windowSeconds"] as? Int == 300)
        let bytes = try PropertyListSerialization.data(fromPropertyList: encoded, format: .binary, options: 0)
        let decoded = try #require(
            PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        #expect(LinkPayload.context(decoded) == context)
    }

    @Test func anOpenCaptureSurvivesEncodingAndHoldsTheWindowOpen() throws {
        let open = LinkContext(joinableCaptureEndedAt: nil, window: .default, heldOpenByCapture: true)
        let encoded = LinkPayload.context(open)
        #expect(Set(encoded.keys) == ["windowSeconds", "heldOpenByCapture"])
        let bytes = try PropertyListSerialization.data(fromPropertyList: encoded, format: .binary, options: 0)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        let decoded = try #require(LinkPayload.context(plist))
        #expect(decoded == open)
        #expect(decoded.continuesNote(at: .distantFuture))
    }

    @Test func earlyAcknowledgementsWaitForActivationAndDoNotCrossAWatchSwitch() {
        let harness = LinkHarness()
        let first = LinkMessage.acknowledgement(harness.ids.make())
        let second = LinkMessage.acknowledgement(harness.ids.make())
        let watchB = LinkMessage.acknowledgement(harness.ids.make())
        var pending = PendingLinkMessages()

        let actions = [
            pending.route(first, session: .inactive, switchingWatch: false),
            pending.route(second, session: .inactive, switchingWatch: false),
            pending.route(first, session: .inactive, switchingWatch: false),
        ]
        #expect(actions == [.queued, .queued, .queued])
        #expect(pending.drainIfActive(.inactive).isEmpty)
        #expect(pending.drainIfActive(.ready) == [first, second])
        #expect(pending.drainIfActive(.ready).isEmpty)
        #expect(pending.route(first, session: .ready, switchingWatch: false) == .deliverNow)

        // Switching away from Watch A clears pending acks and refuses to queue A's late acks for Watch B.
        #expect(pending.route(first, session: .inactive, switchingWatch: false) == .queued)
        pending.clear()
        #expect(pending.route(second, session: .inactive, switchingWatch: true) == .droppedForWatchSwitch)
        #expect(pending.drainIfActive(.ready).isEmpty)

        // Once Watch B begins activating (switchingWatch == false), its own early acks queue and drain normally.
        #expect(pending.route(watchB, session: .inactive, switchingWatch: false) == .queued)
        #expect(pending.drainIfActive(.ready) == [watchB])
    }

    @Test func oversizedPayloadsAreRejectedForCurrentAndNewerManifests() throws {
        let harness = LinkHarness()
        let layer = PosixFileLayer()
        let log = KeptLog()
        let receiver = WatchInboxReceiver(locations: harness.locations, layer: layer, log: KnotLog(.link, sink: log))

        let sparse = harness.root.appending(path: "sparse-oversized.m4a", directoryHint: .notDirectory)
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: UInt64(WatchInboxReceiver.defaultMaxPayloadBytes + 1))
        try handle.close()

        let (fixture, _) = try harness.convertedRecording(bytes: Data([1, 2, 3]))
        var manifest = fixture
        manifest.payloadSHA256 = sha256(Data([1, 2, 3]))
        manifest.payloadByteCount = 3
        let capture = manifest.captureID
        #expect(receiver.receive(ReceivedFile(url: sparse, manifest: try manifest.encoded())) == .rejected)
        #expect(!layer.exists(harness.locations.inboxPayload(capture, kind: .voice)))
        #expect(!layer.exists(harness.locations.inboxManifest(capture)))

        // Declared oversized byte count is rejected even with a small file.
        var declaredOversized = manifest
        declaredOversized.captureID = harness.ids.make()
        declaredOversized.payloadByteCount = WatchInboxReceiver.defaultMaxPayloadBytes + 1
        let small = harness.root.appending(path: "small.m4a", directoryHint: .notDirectory)
        try Data([1, 2, 3]).write(to: small)
        #expect(receiver.receive(ReceivedFile(url: small, manifest: try declaredOversized.encoded())) == .rejected)

        // Newer-format manifests also enforce the payload size bound.
        let newerCapture: CaptureID = harness.ids.make()
        let newerManifest = Data(
            #"{"format":999,"capture_id":"\#(newerCapture.description)","kind":"voice"}"#.utf8)
        #expect(receiver.receive(ReceivedFile(url: sparse, manifest: newerManifest)) == .rejected)
        #expect(!layer.exists(harness.locations.inboxPayload(newerCapture, kind: .voice)))
        #expect(!layer.exists(harness.locations.inboxManifest(newerCapture)))

        // Wrapper FileLayer around PosixFileLayer must still enforce the bound without calling layer.read.
        struct RefusingReadLayer: FileLayer {
            let base = PosixFileLayer()
            func createFolder(_ url: URL) throws(KnotError) { try base.createFolder(url) }
            func write(_ data: Data, to url: URL) throws(KnotError) { try base.write(data, to: url) }
            func syncFile(_ url: URL) throws(KnotError) { try base.syncFile(url) }
            func rename(_ source: URL, to destination: URL) throws(KnotError) {
                try base.rename(source, to: destination)
            }
            func syncFolder(_ url: URL) throws(KnotError) { try base.syncFolder(url) }
            func remove(_ url: URL) throws(KnotError) { try base.remove(url) }
            func read(_ url: URL) throws(KnotError) -> Data {
                Issue.record("Oversized file should never fall back to unbounded layer.read")
                throw KnotError.writeFailed
            }
            func exists(_ url: URL) -> Bool { base.exists(url) }
            func entryKind(_ url: URL) -> FileEntryKind? { base.entryKind(url) }
            func contents(of folder: URL) throws(KnotError) -> [String] { try base.contents(of: folder) }
        }
        let wrappedReceiver = WatchInboxReceiver(
            locations: harness.locations, layer: RefusingReadLayer(), log: KnotLog(.link, sink: log))
        #expect(wrappedReceiver.receive(ReceivedFile(url: sparse, manifest: try manifest.encoded())) == .rejected)
        #expect(wrappedReceiver.receive(ReceivedFile(url: sparse, manifest: newerManifest)) == .rejected)
        // Even when the URL does not exist on disk (e.g. a virtual/remapped path), the default
        // reader never falls back to unbounded layer.read.
        let unmapped = harness.root.appending(path: "missing-virtual.m4a", directoryHint: .notDirectory)
        #expect(wrappedReceiver.receive(ReceivedFile(url: unmapped, manifest: try manifest.encoded())) == .rejected)
        let readFailed = try #require(log.lines("watch_inbox_read_failed").last)
        #expect(readFailed.fields.contains(.capture(capture)))
        #expect(readFailed.fields.contains(.number("errno", Int(ENOENT))))

        #expect(
            log.lines("watch_inbox_payload_too_large").map(\.fields) == [
                [.capture(capture)], [.capture(declaredOversized.captureID)], [.capture(newerCapture)],
                [.capture(capture)], [.capture(newerCapture)],
            ])
    }

    @Test func relaunchedFakeTransportsRetirePriorActivationBookkeeping() async {
        let harness = LinkHarness()
        harness.system.activatesByItself = false
        let first = harness.system.launch(.phone)
        harness.system.completeActivation(.phone)
        #expect(first.state == .ready)

        harness.system.holdsEvents = true
        let second = harness.system.launch(.phone)
        #expect(first.hasEnded)
        #expect(first.state == .inactive)
        #expect(second.state == .inactive)
        harness.system.setState(.ready, of: .phone)
        harness.system.holdsEvents = false

        second.beginActivation()
        harness.system.completeActivation(.phone)
        #expect(second.state == .ready)
        #expect(second.eventsYielded == 1)
    }

    @Test(arguments: [true, false])
    func phoneCanBeginActivationSynchronouslyAndAwaitItLater(_ automatic: Bool) async {
        let harness = LinkHarness()
        harness.system.activatesByItself = automatic
        let transport = harness.system.launch(.phone)
        let phone = KnotLinkLive.wire(locations: harness.locations, layer: PosixFileLayer(), transport: transport) {
            _ in
        }

        phone.beginActivation()
        #expect(transport.beginActivationCalls == 1)
        #expect(transport.state == (automatic ? .ready : .inactive))
        if !automatic { harness.system.completeActivation(.phone) }

        harness.system.holdsEvents = true
        harness.system.setState(.ready, of: .phone)
        harness.system.holdsEvents = false
        phone.beginActivation()
        await phone.activate()
        #expect(transport.state == .ready)
        #expect(transport.beginActivationCalls == 2)
        #expect(harness.system.held(for: .phone) == [.stateChanged(.ready)])
        #expect(transport.eventsYielded == 0)
    }

    @Test(arguments: [true, false])
    func acknowledgementSettlesRegardlessOfSenderCompletionOrder(_ ackFirst: Bool) async throws {
        let harness = LinkHarness()
        let (link, _) = harness.launchWatch()
        let capture = try await harness.sendNew(on: link)
        await harness.settle(link)

        let transfer = try #require(harness.outstanding(capture).first)
        harness.system.holdsEvents = true
        #expect(harness.system.finish(capture, as: .arrives))
        let ack = LinkEvent.message(.acknowledgement(capture))
        let finish = LinkEvent.fileFinished(captureID: capture, attempt: transfer.attempt, failure: nil)
        #expect(Set(harness.system.held()) == [ack, finish])
        let first = ackFirst ? ack : finish
        let second = ackFirst ? finish : ack
        harness.system.releaseHeld { _ in [first] }
        await harness.settle(link)
        #expect(harness.inOutbox(capture) == !ackFirst)
        harness.system.releaseHeld { _ in [second, ack, finish] }
        await harness.settle(link)
        await SuiteWait.until("acknowledgement reported") { harness.acknowledgementsSeen == [capture] }
        #expect(!harness.inOutbox(capture))
        #expect(harness.outstanding(capture).isEmpty)
        #expect(harness.acknowledgementsSeen == [capture])
        #expect(harness.system.timesQueued(capture) == 1)
    }

    @Test func repeatedFailureWaitsForAnotherTrigger() async throws {
        let harness = LinkHarness()
        let (link, _) = harness.launchWatch()
        let capture = try await harness.sendNew(on: link)
        await harness.settle(link)

        for _ in 0..<2 {
            #expect(harness.system.finish(capture, as: .fails(.deliveryFailed)))
            await harness.settle(link)
        }
        #expect(harness.outstanding(capture).isEmpty)
        #expect(harness.system.timesQueued(capture) == 2)
        #expect(await link.states()[capture] == .waiting)
        await link.resume(.appForeground)
        await harness.settle(link)
        #expect(harness.system.timesQueued(capture) == 3)
        #expect(harness.outstanding(capture).count == 1)
    }

    @Test func checksumMismatchesSurviveAReceiverRelaunch() throws {
        let harness = LinkHarness()
        let layer = PosixFileLayer()
        let (fixture, url) = try harness.convertedRecording()
        var manifest = fixture
        let intact = try Data(contentsOf: url)
        manifest.payloadSHA256 = sha256(intact)
        manifest.payloadByteCount = Int64(intact.count)
        let bytes = try manifest.encoded()
        var damaged = intact
        damaged[damaged.startIndex] ^= 0xFF
        let payload = harness.locations.inboxPayload(manifest.captureID, kind: .voice)
        let savedManifest = harness.locations.inboxManifest(manifest.captureID)

        do {
            let first = WatchInboxReceiver(locations: harness.locations, layer: layer)
            for _ in 1...2 {
                try damaged.write(to: url)
                #expect(first.receive(ReceivedFile(url: url, manifest: bytes)) == .rejected)
                #expect(!layer.exists(payload))
            }
        }

        let relaunched = WatchInboxReceiver(locations: harness.locations, layer: layer)
        try damaged.write(to: url)
        #expect(relaunched.receive(ReceivedFile(url: url, manifest: bytes)) == .kept(manifest.captureID))
        #expect(try layer.read(payload) == damaged)
        #expect(try layer.read(savedManifest) == bytes)
        #expect(layer.exists(url))

        let counters = harness.locations.sharedRoot.appending(path: "WatchMismatchCounts", directoryHint: .isDirectory)
        #expect(try layer.contents(of: counters).isEmpty)
        try intact.write(to: url)
        #expect(relaunched.receive(ReceivedFile(url: url, manifest: bytes)) == .verified(manifest.captureID))
        #expect(try layer.read(payload) == intact)
    }

    @Test(arguments: [true, false])
    func copiesReadOnlyTransfersIntoTheInbox(_ keepDamagedFirst: Bool) throws {
        let harness = LinkHarness()
        let layer = PosixFileLayer()
        let intact = Data([1, 2, 3])
        let damaged = Data([0, 2, 3])
        var (manifest, _) = try harness.convertedRecording(bytes: intact)
        manifest.payloadSHA256 = sha256(intact)
        manifest.payloadByteCount = Int64(intact.count)
        let encoded = try manifest.encoded()

        let manager = FileManager.default
        let source = harness.root.appending(path: "Received", directoryHint: .isDirectory)
        try manager.createDirectory(at: source, withIntermediateDirectories: false)
        let intactURL = source.appending(path: "intact.m4a")
        let damagedURL = source.appending(path: "damaged.m4a")
        try intact.write(to: intactURL)
        try damaged.write(to: damagedURL)
        try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: intactURL.path)
        try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: damagedURL.path)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: source.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path) }

        let capture = manifest.captureID
        let payload = harness.locations.inboxPayload(capture, kind: .voice)
        let savedManifest = harness.locations.inboxManifest(capture)
        let log = KeptLog()
        let receiver = WatchInboxReceiver(locations: harness.locations, layer: layer, log: KnotLog(.link, sink: log))
        let damagedFile = ReceivedFile(url: damagedURL, manifest: encoded)
        if keepDamagedFirst {
            #expect(receiver.receive(damagedFile) == .rejected)
            #expect(receiver.receive(damagedFile) == .rejected)
            #expect(receiver.receive(damagedFile) == .kept(capture))
            #expect(try layer.read(payload) == damaged)
            #expect(try layer.read(savedManifest) == encoded)
            #expect(log.lines("watch_inbox_kept").map(\.fields) == [[.capture(capture)]])
        }

        #expect(receiver.receive(ReceivedFile(url: intactURL, manifest: encoded)) == .verified(capture))
        #expect(receiver.receive(damagedFile) == .rejected)
        #expect(try layer.read(payload) == intact)
        #expect(try layer.read(savedManifest) == encoded)
        for (url, bytes) in [(intactURL, intact), (damagedURL, damaged)] {
            #expect(try layer.read(url) == bytes)
            #expect(try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o444)
        }
        #expect(try manager.attributesOfItem(atPath: source.path)[.posixPermissions] as? Int == 0o555)
        #expect(log.lines("watch_inbox_verified").map(\.fields) == [[.capture(capture)]])
        #expect(log.lines("watch_inbox_damaged_retry_rejected").map(\.fields) == [[.capture(capture)]])
    }

    @Test func theVerifiedPayloadAndManifestSurviveAPowerCut() throws {
        let harness = LinkHarness()
        let layer = PowerCutFileLayer()
        let container = URL(fileURLWithPath: "/watch-receipt", isDirectory: true)
        try DurableFile(layer: layer, root: container).makeFolder(container)
        let locations = StoreLocations.testing(root: container)
        let data = Data([1, 2, 3])
        var (manifest, _) = try harness.convertedRecording(bytes: data)
        manifest.payloadSHA256 = sha256(data)
        manifest.payloadByteCount = Int64(data.count)
        let encoded = try manifest.encoded()
        let source = URL(fileURLWithPath: "/watch-transport", isDirectory: true)
        let url = source.appending(path: "capture.m4a")
        try DurableFile(layer: layer, root: source).place(data, at: url)
        layer.denyOpening(source)

        let receiver = WatchInboxReceiver(
            locations: locations, layer: layer,
            readSource: { url, limit, _ throws(KnotError) in
                let bytes = try layer.read(url)
                return Int64(bytes.count) <= limit ? bytes : nil
            })
        try #require(receiver.receive(ReceivedFile(url: url, manifest: encoded)) == .verified(manifest.captureID))
        layer.cutPower()
        #expect(try layer.read(url) == data)
        #expect(try layer.read(locations.inboxPayload(manifest.captureID, kind: .voice)) == data)
        #expect(try layer.read(locations.inboxManifest(manifest.captureID)) == encoded)
    }

    private struct ForecastSettings: SettingsStore {
        let settings: Settings
        let loads = Box(0)

        func load() async throws(KnotError) -> Settings {
            loads.update { $0 += 1 }
            return settings
        }

        func save(_ settings: Settings) async throws(KnotError) { throw .portUnavailable }

        func changes() -> AsyncStream<Settings> { AsyncStream { $0.finish() } }
    }

    @Test func thePhonePublishesTheForecastAnchorAndClearsItWhenTheNoteIsDeleted() async throws {
        let harness = LinkHarness()
        let (_, watch) = harness.launchWatch()
        let transport = harness.system.launch(.phone)
        let phone = KnotLinkLive.wire(locations: harness.locations, layer: PosixFileLayer(), transport: transport) {
            _ in
        }
        await phone.activate()

        let device: DeviceID = harness.ids.make()
        let source = SegmentOrigin.device(device)
        let window = try AppendWindow(minutes: 8)
        let notes = InMemoryNoteStore(clock: harness.clock, ids: harness.ids, deviceID: device, window: window)
        var environment = AppEnvironment.unavailable
        environment.notes = notes
        environment.clock = harness.clock
        let settings = ForecastSettings(settings: Settings(appendWindow: .off))
        environment.settings = settings

        let ended = harness.clock.now()
        let receipt = try await notes.record(
            NewCapture(
                id: harness.ids.make(), kind: .typed, origin: CaptureOrigin(source: source, surface: .app),
                launchID: harness.ids.make(), placement: .window, startedAt: ended.addingTimeInterval(-1),
                endedAt: ended, body: .text("Synthetic")))
        harness.clock.advance(by: 1)
        try await phone.publishForecast(environment: environment, source: source)
        #expect(watch.receivedContext == LinkContext(joinableCaptureEndedAt: ended, window: window))
        #expect(settings.loads.value == 0, "A settings read could see a different append window.")

        _ = try await notes.delete(.note(receipt.noteID))
        try await phone.publishForecast(environment: environment, source: source)
        #expect(watch.receivedContext == LinkContext(joinableCaptureEndedAt: nil, window: window))
        #expect(settings.loads.value == 0)
    }

    @Test func theThirdDamagedDeliveryIsKeptAndAnIntactDeliveryIsAcknowledgedBeforeIngest() async throws {
        let harness = LinkHarness()
        let (link, _) = harness.launchWatch()
        let transport = harness.system.launch(.phone)
        let (manifest, url) = try harness.convertedRecording()
        let capture = manifest.captureID
        let intact = try Data(contentsOf: url)
        let payload = harness.locations.inboxPayload(capture, kind: .voice)
        let savedManifest = harness.locations.inboxManifest(capture)
        let ingested = Box<[(CaptureID, Bool)]>([])
        let phone = KnotLinkLive.wire(locations: harness.locations, layer: PosixFileLayer(), transport: transport) {
            id in
            let ackWasQueued = harness.system.held().contains(.message(.acknowledgement(id)))
            ingested.update { $0.append((id, ackWasQueued)) }
        }
        await phone.activate()
        try await link.send(manifest, file: url)
        await harness.settle(link)
        harness.system.holdsEvents = true

        for mismatch in 1...3 {
            #expect(harness.system.finish(capture, as: .arrivesDamaged))
            #expect(!harness.system.held().contains(.message(.acknowledgement(capture))))
            #expect(FileManager.default.fileExists(atPath: payload.path) == (mismatch == 3))
            #expect(FileManager.default.fileExists(atPath: savedManifest.path) == (mismatch == 3))
            harness.system.releaseHeld()
            await harness.settle(link)
            await link.resume(.appForeground)
        }
        await SuiteWait.until("damaged receipt reached ingest") { ingested.value.count == 1 }
        #expect(try Data(contentsOf: payload) != intact)
        #expect(harness.system.finish(capture, as: .arrives))
        await SuiteWait.until("verified receipt reached ingest") { ingested.value.count == 2 }
        #expect(ingested.value.map { $0.0 } == [capture, capture])
        #expect(ingested.value.map { $0.1 } == [false, true])
        #expect(try Data(contentsOf: payload) == intact)
        #expect(try CaptureManifest.decode(Data(contentsOf: savedManifest)).payloadSHA256 == sha256(intact))
        harness.system.releaseHeld()
        await harness.settle(link)
        #expect(!harness.inOutbox(capture))
        withExtendedLifetime(phone) {}
    }
}
