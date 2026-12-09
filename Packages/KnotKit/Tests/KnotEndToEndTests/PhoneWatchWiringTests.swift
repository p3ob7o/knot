import CryptoKit
import Foundation
import KnotFakes
import KnotLink
import KnotTestSupport
import KnotUI
import Synchronization
import Testing

@testable import KnotApp
@testable import KnotCore

@Suite struct PhoneWatchWiringTests {
    @Test func deliveryIsAcknowledgedBeforeAStoreThatFailsToOpen() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let delivery = WatchDelivery(folder)
        let file = try delivery.file(intact: true)
        transport.onActivate.withLock { $0 = { transport.deliver(file) } }

        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.stepFailure = { step in
            guard step == .openStore else { return nil }
            #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
            #expect(inboxManifests(folder.locations).count == 1)
            return KnotError.storeBusy
        }
        let composition = folder.compose(seams: seams)
        let report = await composition.runLaunchSequence()
        #expect(report.outcome(of: .openStore) == .failed(KnotError.storeBusy.code))
        #expect(transport.forecasts.isEmpty)
        #expect(try Data(contentsOf: delivery.savedPayload) == delivery.audio)
    }

    @Test func thirdMismatchCreatesAFailedRowAndAnIntactRetryAdoptsIt() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        let composition = folder.compose(seams: seams)
        _ = await composition.runLaunchSequence()
        let delivery = WatchDelivery(folder)
        let notes = composition.environment.notes

        for attempt in 1...3 {
            transport.deliver(try delivery.file(intact: false))
            #expect(FileManager.default.fileExists(atPath: delivery.savedPayload.path) == (attempt == 3))
            if attempt < 3 { #expect(try await notes.capture(delivery.id) == nil) }
            #expect(transport.acknowledgements.isEmpty)
        }
        let failed = CaptureOutcome.failed(KnotError.checksumMismatch.code)
        await expectCapture(delivery.id, outcome: failed, in: notes)
        let first = try #require(try await notes.segment(SegmentID(delivery.id)))
        #expect(first.kind == .keptInboxItem)
        #expect(first.state.keptInboxItemReason == KnotError.checksumMismatch.code)
        let note = try #require(try await notes.note(first.noteID))
        let items = SegmentPresenter.items(for: note, assets: [:], thisDevice: composition.deviceID, speech: .ready)
        #expect(items.first?.stateLabel == "Watch recording damaged. Keep your Watch nearby to retry.")
        let row = StreamRowModel(note, thisDevice: composition.deviceID, speech: .ready)
        #expect(row.title == "Watch recording damaged")
        #expect(row.hasFailed)
        #expect(try await notes.keptFiles(of: delivery.id).map(\.role).contains(.payload(.voice)))

        transport.deliver(try delivery.file(intact: true))
        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        await expectCapture(delivery.id, outcome: .stored, in: notes)
        let adopted = try #require(try await notes.segment(SegmentID(delivery.id)))
        #expect(adopted.noteID == first.noteID)
        #expect(adopted.kind == .voice)
        #expect(try await notes.keptFiles(of: delivery.id).isEmpty)
        let asset = try #require(
            try await composition.environment.assets.find(AssetID(delivery.id), kind: .audio))
        #expect(asset.sha256 == delivery.sha256)
    }

    private func expectCapture(_ capture: CaptureID, outcome: CaptureOutcome, in notes: any NoteStore) async {
        let changes = notes.changeSignals()
        let matched = await SuiteWait.value("the Watch capture to reach \(outcome)") {
            if (try? await notes.capture(capture))?.outcome == outcome { return true }
            for await _ in changes {
                if (try? await notes.capture(capture))?.outcome == outcome { return true }
            }
            return false
        }
        #expect(matched == true)
    }

    @Test func publicationTracksOpenAndClosedCapturesSettingsAndForeground() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let lifecycle = FakeLifecycle()
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.lifecycle = lifecycle
        let composition = folder.compose(seams: seams)
        _ = await composition.runLaunchSequence()
        let environment = composition.environment
        #expect(transport.forecasts.first == LinkContext(joinableCaptureEndedAt: nil, window: .default))

        let draft = try await typeLine("Synthetic Watch forecast", in: composition)
        await SuiteWait.until("the open draft holds the Watch window open") {
            transport.forecasts.last?.heldOpenByCapture == true
        }
        #expect(transport.forecasts.last?.continuesNote(at: .distantFuture) == true)

        _ = try await environment.engine.end(draft.captureID)
        let ended = try #require(try await environment.notes.capture(draft.captureID)?.endedAt)
        await SuiteWait.until("the closed capture supplies the Watch anchor") {
            transport.forecasts.last == LinkContext(joinableCaptureEndedAt: ended, window: .default)
        }
        let window = try AppendWindow(minutes: 11)
        var settings = try await environment.settings.load()
        settings.appendWindow = window
        try await environment.settings.save(settings)
        await SuiteWait.until("the anchor and the edited append window arrive together") {
            transport.forecasts.last == LinkContext(joinableCaptureEndedAt: ended, window: window)
        }

        let count = transport.forecasts.count
        lifecycle.send(.cameForward)
        await SuiteWait.until("foreground republishes the forecast") { transport.forecasts.count > count }
        #expect(transport.forecasts.last == LinkContext(joinableCaptureEndedAt: ended, window: window))
    }

    @Test("The app delegate's call starts the Watch link's activation at once, before the launch")
    func activateWatchLinkStartsActivationBeforeTheLaunch() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        let live = folder.compose(seams: seams)
        let app = AppComposition(environment: live.environment, live: live, context: live.uiContext)

        app.activateWatchLink()
        #expect(transport.activations == [.begin])
        _ = try #require(await SuiteWait.value("the launch sequence") { await app.runLaunchSequence() })
        #expect(transport.activations == [.begin, .activate])
    }

    @Test("The app delegate's call does nothing on .preview, or where there is no Watch link")
    func activateWatchLinkWithoutALinkDoesNothing() async throws {
        let preview = AppComposition(
            environment: .preview, live: nil,
            context: UIContext(thisDevice: AppEnvironment.preview.ids.make(), sync: .notInThisBuild))
        preview.activateWatchLink()
        #expect(await preview.runLaunchSequence() == nil)

        let folder = LiveFolder()
        defer { folder.remove() }
        let live = folder.compose()
        #expect(live.phoneWatchLink == nil)
        let app = AppComposition(environment: live.environment, live: live, context: live.uiContext)
        app.activateWatchLink()
    }

    @Test("A Watch file ingested while the store is open holds background time around its ingest")
    func ingestOfADeliveryHoldsBackgroundTime() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        let composition = folder.compose(seams: seams)
        _ = try #require(await launch(composition))
        #expect(time.events(LiveComposition.watchIngestHold).isEmpty)

        let delivery = WatchDelivery(folder)
        transport.deliver(try delivery.file(intact: true))
        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        await expectCapture(delivery.id, outcome: .stored, in: composition.environment.notes)
        await SuiteWait.until("the Watch ingest's background time is released") {
            time.events(LiveComposition.watchIngestHold).count == 2
        }
        // Held while the item was still in `Inbox/`, released once the store had taken it.
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=1", "release inbox=0"])
    }

    @Test("A Watch file that came before recovery ended is answered after it, with background time held")
    func deliveryDuringRecoveryHoldsBackgroundTimeForTheCatchUp() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        let delivery = WatchDelivery(folder)
        let file = try delivery.file(intact: true)
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        let composition = folder.compose(seams: seams)
        let latch = composition.recoveryLatch
        // As the store's opening ends, the store is open and recovery has not begun: the
        // delivery's event ingests nothing, and waits for the latch to answer it once recovery
        // has ended.
        time.onRelease.withLock {
            $0 = { name in
                guard name == "knot.launch.open-store" else { return }
                transport.deliver(file)
                await SuiteWait.until("the delivery's event waits for recovery") { latch.eventWaits }
            }
        }
        let report = try #require(await launch(composition))
        #expect(report.outcome(of: .recovery) == .done)

        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        #expect(!composition.recoveryLatch.eventWaits)
        // Recovery's own ingest stored the item; the catch-up after it held and released.
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0", "release inbox=0"])
        await expectCapture(delivery.id, outcome: .stored, in: composition.environment.notes)
    }

    @Test("A Watch file that comes while the store is not open holds no background time")
    func deliveryWhileTheStoreIsClosedHoldsNothing() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        seams.stepFailure = { $0 == .openStore ? KnotError.storeBusy : nil }
        let composition = folder.compose(seams: seams)
        let report = try #require(await launch(composition))
        #expect(report.outcome(of: .openStore) == .failed(KnotError.storeBusy.code))
        if case .open = composition.gate.phase { Issue.record("The store opened.") }

        let delivery = WatchDelivery(folder)
        transport.deliver(try delivery.file(intact: true))
        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        // Nothing marks the end of an event the store's gate turns away, so the test gives the
        // link's ingest a while to run; a hold taken in it would be recorded by then.
        try await Task.sleep(for: .milliseconds(250))
        #expect(time.events(LiveComposition.watchIngestHold).isEmpty)
        #expect(inboxManifests(folder.locations).count == 1)
    }
}

/// The background time the Watch tests give the composition: each hold and release by name,
/// with how many manifests `Inbox/` held at that moment.
private final class WatchIngestTime: BackgroundTimeHold {
    private let locations: StoreLocations
    private let log = Mutex<[(name: String, event: String)]>([])
    /// Runs as a hold is released, before the release is recorded.
    let onRelease = Mutex<(@Sendable (String) async -> Void)?>(nil)

    init(_ locations: StoreLocations) { self.locations = locations }

    func events(_ name: String) -> [String] {
        log.withLock { $0.filter { $0.name == name }.map(\.event) }
    }

    func hold(_ name: String) async -> any BackgroundTimeRelease {
        note("hold", name)
        return Release(name: name, time: self)
    }

    fileprivate func released(_ name: String) async {
        await onRelease.withLock({ $0 })?(name)
        note("release", name)
    }

    private func note(_ event: String, _ name: String) {
        let count = inboxManifests(locations).count
        log.withLock { $0.append((name, "\(event) inbox=\(count)")) }
    }

    private struct Release: BackgroundTimeRelease {
        let name: String
        let time: WatchIngestTime
        func release() async { await time.released(name) }
    }
}

private struct WatchDelivery {
    let id = CaptureID(uuid: UUID())
    let folder: LiveFolder
    let endedAt = Date.now
    let launchID = LaunchID(uuid: UUID())
    let deviceID = DeviceID(uuid: UUID())
    let audio = Data(repeating: 7, count: 4096)

    init(_ folder: LiveFolder) { self.folder = folder }

    var sha256: String { SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined() }
    var savedPayload: URL { folder.locations.inboxPayload(id, kind: .voice) }

    func file(intact: Bool) throws -> ReceivedFile {
        let manifest = CaptureManifest(
            captureID: id, kind: .voice,
            origin: CaptureOrigin(source: .device(deviceID), surface: .watch),
            launchID: launchID, startedAt: endedAt.addingTimeInterval(-2), endedAt: endedAt,
            duration: .seconds(2), placement: .window, revision: 1, payloadByteCount: Int64(audio.count),
            payloadSHA256: sha256)
        let url = folder.container.appending(path: "fixture-\(UUID()).m4a")
        try (intact ? audio : Data(repeating: 8, count: audio.count)).write(to: url)
        return ReceivedFile(url: url, manifest: try manifest.encoded())
    }
}

private final class PhoneTransport: LinkTransport {
    private let receiver = Mutex<(@Sendable (ReceivedFile) -> LinkMessage?)?>(nil)
    private let sent = Mutex<[LinkMessage]>([])
    private let contexts = Mutex<[LinkContext]>([])
    private let activationCalls = Mutex<[Activation]>([])
    let onActivate = Mutex<(@Sendable () -> Void)?>(nil)

    enum Activation: Equatable { case begin, activate }

    /// The calls that started or awaited activation, in order.
    var activations: [Activation] { activationCalls.withLock { $0 } }
    var acknowledgements: [LinkMessage] { sent.withLock { $0 } }
    var forecasts: [LinkContext] { contexts.withLock { $0 } }
    var state: LinkSessionState { .ready }
    var receivedContext: LinkContext? { nil }
    var events: AsyncStream<LinkEvent> { AsyncStream { $0.finish() } }

    func beginActivation() { activationCalls.withLock { $0.append(.begin) } }

    func activate() async -> LinkSessionState {
        activationCalls.withLock { $0.append(.activate) }
        let callback = onActivate.withLock { action in
            defer { action = nil }
            return action
        }
        callback?()
        return .ready
    }

    func deliver(_ file: ReceivedFile) {
        let receive = receiver.withLock { $0 }
        if let message = receive?(file) { send(message) }
    }

    func queueFile(_ url: URL, manifest: CaptureManifest, attempt: LinkAttempt) {}
    func outstandingFiles() -> [OutstandingFile] { [] }
    func cancelFile(captureID: CaptureID, attempt: LinkAttempt) {}

    func setFileReceiver(_ receive: @escaping @Sendable (ReceivedFile) -> LinkMessage?) {
        receiver.withLock { $0 = receive }
    }

    func send(_ message: LinkMessage) { sent.withLock { $0.append(message) } }

    func updateContext(_ context: LinkContext) throws(KnotError) { contexts.withLock { $0.append(context) } }
}
