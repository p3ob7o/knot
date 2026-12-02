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
    let onActivate = Mutex<(@Sendable () -> Void)?>(nil)

    var acknowledgements: [LinkMessage] { sent.withLock { $0 } }
    var forecasts: [LinkContext] { contexts.withLock { $0 } }
    var state: LinkSessionState { .ready }
    var receivedContext: LinkContext? { nil }
    var events: AsyncStream<LinkEvent> { AsyncStream { $0.finish() } }

    func activate() async -> LinkSessionState {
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
