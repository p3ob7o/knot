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
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0", "release inbox=0"])
        time.clear()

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

    @Test("A Watch file already in Inbox/ when recovery starts holds background time around recovery's scan")
    func deliveryBeforeRecoveryHoldsBackgroundTimeAroundRecoveryScan() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        let delivery = WatchDelivery(folder)
        let file = try delivery.file(intact: true)
        let handledBeforeOpen = Mutex(false)
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        seams.watchDeliveryHandled = { handledBeforeOpen.withLock { $0 = true } }
        let composition = folder.compose(seams: seams)
        // Deliver before launch opens the store: receive() finishes without holding, leaving the
        // item in `Inbox/` so recovery's own scan must acquire and release the background hold.
        transport.deliver(file)
        await SuiteWait.until("the pre-open delivery handler finishes") { handledBeforeOpen.withLock { $0 } }
        #expect(time.events(LiveComposition.watchIngestHold).isEmpty)
        #expect(inboxManifests(folder.locations).count == 1)

        let report = try #require(await launch(composition))
        #expect(report.outcome(of: .recovery) == .done)

        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=1", "release inbox=0"])
        await expectCapture(delivery.id, outcome: .stored, in: composition.environment.notes)
    }

    @Test("A Watch file that arrives after recovery's scan is ingested by catch-up with background time held")
    func deliveryAfterRecoveryScanHoldsBackgroundTimeForCatchUp() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        let delivery = WatchDelivery(folder)
        let file = try delivery.file(intact: true)
        let handled = Mutex(false)
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        seams.watchDeliveryHandled = { handled.withLock { $0 = true } }
        let delivered = Mutex(false)
        // Deliver after LaunchRecovery's inbox scan has already finished, before recoveryLatch.end():
        // removing the post-recovery catch-up ingest would leave this file stranded in `Inbox/`.
        seams.afterRecoveryBeforeCatchUp = {
            #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0", "release inbox=0"])
            time.clear()
            transport.deliver(file)
            delivered.withLock { $0 = true }
            await SuiteWait.until("the mid-recovery delivery hands off its hold") { handled.withLock { $0 } }
        }
        let composition = folder.compose(seams: seams)
        let report = try #require(await launch(composition))
        #expect(report.outcome(of: .recovery) == .done)
        #expect(delivered.withLock { $0 })

        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        #expect(!composition.recoveryLatch.eventWaits)
        await SuiteWait.until("the catch-up hold is released") {
            time.events(LiveComposition.watchIngestHold).count == 2
        }
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=1", "release inbox=0"])
        await expectCapture(delivery.id, outcome: .stored, in: composition.environment.notes)
    }

    @Test("Recovery started on an empty inbox still holds before the first Watch write if the handler is delayed")
    func recoveryScanWithPausedWatchHandlerHoldsBeforeFirstWrite() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        let delivery = WatchDelivery(folder)
        let file = try delivery.file(intact: true)
        let pauseHandler = PauseGate()
        let handlerParked = Mutex(false)
        let handlerDone = Mutex(false)
        let holdAtAssetMove = Mutex<Bool?>(nil)
        let holdAtStoreIngest = Mutex<Bool?>(nil)
        defer { pauseHandler.resume() }

        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        seams.beforeWatchDeliveryHold = {
            handlerParked.withLock { $0 = true }
            await pauseHandler.wait()
        }
        seams.watchDeliveryHandled = { handlerDone.withLock { $0 = true } }
        seams.afterRecoveryHoldCheck = {
            #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0"])
            transport.deliver(file)
            await SuiteWait.until("the Watch handler parks before acquiring its hold") {
                handlerParked.withLock { $0 }
            }
            #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0"])
        }
        seams.beforeAssetMove = { asset in
            if asset == AssetID(delivery.id) {
                let events = time.events(LiveComposition.watchIngestHold)
                holdAtAssetMove.withLock { $0 = (events == ["hold inbox=0"]) }
            }
        }
        seams.beforeStoreIngest = { capture in
            if capture == delivery.id {
                let events = time.events(LiveComposition.watchIngestHold)
                holdAtStoreIngest.withLock { $0 = (events == ["hold inbox=0"]) }
            }
        }

        let composition = folder.compose(seams: seams)
        let report = try #require(await launch(composition))
        #expect(report.outcome(of: .recovery) == .done)
        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        // One continuous hold spans both the asset move and the store commit with no release between them.
        #expect(holdAtAssetMove.withLock { $0 } == true)
        #expect(holdAtStoreIngest.withLock { $0 } == true)
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0", "release inbox=0"])
        #expect(!time.isCurrentlyHeld(LiveComposition.watchIngestHold))
        #expect(!(await composition.watchHolds.isHeld))

        pauseHandler.resume()
        await SuiteWait.until("the paused Watch handler completes") { handlerDone.withLock { $0 } }
        #expect(!time.isCurrentlyHeld(LiveComposition.watchIngestHold))
        #expect(!(await composition.watchHolds.isHeld))
        await expectCapture(delivery.id, outcome: .stored, in: composition.environment.notes)
    }

    @Test("A foreground scan that races ahead of a delayed Watch handler still holds before the first write")
    func foregroundScanWithPausedWatchHandlerHoldsBeforeFirstWrite() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let lifecycle = FakeLifecycle()
        let time = WatchIngestTime(folder.locations)
        let delivery = WatchDelivery(folder)
        let file = try delivery.file(intact: true)
        let pauseHandler = PauseGate()
        let handlerParked = Mutex(false)
        let handlerDone = Mutex(false)
        let cameForwardDone = Mutex(false)
        let holdAtAssetMove = Mutex<Bool?>(nil)
        let holdAtStoreIngest = Mutex<Bool?>(nil)
        defer { pauseHandler.resume() }

        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.lifecycle = lifecycle
        seams.backgroundTime = time
        seams.cameForwardHandled = { cameForwardDone.withLock { $0 = true } }
        seams.beforeWatchDeliveryHold = {
            handlerParked.withLock { $0 = true }
            await pauseHandler.wait()
        }
        seams.watchDeliveryHandled = { handlerDone.withLock { $0 = true } }
        seams.beforeAssetMove = { asset in
            if asset == AssetID(delivery.id) {
                let events = time.events(LiveComposition.watchIngestHold)
                holdAtAssetMove.withLock { $0 = (events == ["hold inbox=1"]) }
            }
        }
        seams.beforeStoreIngest = { capture in
            if capture == delivery.id {
                let events = time.events(LiveComposition.watchIngestHold)
                holdAtStoreIngest.withLock { $0 = (events == ["hold inbox=1"]) }
            }
        }

        let composition = folder.compose(seams: seams)
        _ = try #require(await launch(composition))
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0", "release inbox=0"])
        time.clear()

        transport.deliver(file)
        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        await SuiteWait.until("the Watch handler parks before acquiring its hold") { handlerParked.withLock { $0 } }
        #expect(time.events(LiveComposition.watchIngestHold).isEmpty)

        lifecycle.send(.cameForward)
        await SuiteWait.until("the foreground scan finishes") { cameForwardDone.withLock { $0 } }
        await SuiteWait.until("the scan hold is released") {
            time.events(LiveComposition.watchIngestHold).count == 2
        }
        #expect(holdAtAssetMove.withLock { $0 } == true)
        #expect(holdAtStoreIngest.withLock { $0 } == true)
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=1", "release inbox=0"])

        pauseHandler.resume()
        await SuiteWait.until("the paused Watch handler completes") { handlerDone.withLock { $0 } }
        let finalEvents = time.events(LiveComposition.watchIngestHold)
        #expect(
            finalEvents.count(where: { $0.hasPrefix("hold ") })
                == finalEvents.count(where: { $0.hasPrefix("release ") }))
        await expectCapture(delivery.id, outcome: .stored, in: composition.environment.notes)
    }

    @Test("An overlapping foreground inbox scan keeps the Watch hold active until the rescan stores the Watch file")
    func overlappingForegroundScanKeepsWatchHoldUntilRescanFinishes() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let lifecycle = FakeLifecycle()
        let time = WatchIngestTime(folder.locations)
        let existing = WatchDelivery(folder)
        let incoming = WatchDelivery(folder)
        let pause = PauseGate()
        let enteredExisting = Mutex(false)
        let waitingForScan = Mutex(false)
        let watchHandled = Mutex(false)
        let cameForwardDone = Mutex(false)
        let holdActiveWhenIncomingIngested = Mutex<Bool?>(nil)

        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.lifecycle = lifecycle
        seams.backgroundTime = time
        seams.cameForwardHandled = { cameForwardDone.withLock { $0 = true } }
        seams.watchDeliveryHandled = { watchHandled.withLock { $0 = true } }
        seams.watchDeliveryWaitingForScan = { waitingForScan.withLock { $0 = true } }
        seams.beforeStoreIngest = { capture in
            if capture == existing.id {
                enteredExisting.withLock { $0 = true }
                await pause.wait()
            } else if capture == incoming.id {
                let events = time.events(LiveComposition.watchIngestHold)
                holdActiveWhenIncomingIngested.withLock { $0 = (events == ["hold inbox=1"]) }
            }
        }
        defer { pause.resume() }

        let composition = folder.compose(seams: seams)
        _ = try #require(await launch(composition))
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0", "release inbox=0"])
        time.clear()

        try existing.placeInInbox()
        lifecycle.send(.cameForward)
        await SuiteWait.until("the foreground scan enters store ingest for the existing item") {
            enteredExisting.withLock { $0 }
        }

        transport.deliver(try incoming.file(intact: true))
        #expect(transport.acknowledgements == [.acknowledgement(incoming.id)])
        await SuiteWait.until("the Watch delivery sees alreadyRunning and waits on the active scan") {
            waitingForScan.withLock { $0 }
        }
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=1"])
        #expect(!watchHandled.withLock { $0 })

        pause.resume()
        await SuiteWait.until("the Watch delivery finishes after the rescan") { watchHandled.withLock { $0 } }
        await SuiteWait.until("the foreground scan finishes") { cameForwardDone.withLock { $0 } }
        await SuiteWait.until("the shared hold is released") {
            time.events(LiveComposition.watchIngestHold).count == 2
        }

        #expect(holdActiveWhenIncomingIngested.withLock { $0 } == true)
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=1", "release inbox=0"])
        await expectCapture(existing.id, outcome: .stored, in: composition.environment.notes)
        await expectCapture(incoming.id, outcome: .stored, in: composition.environment.notes)
    }

    @Test("A Watch file that comes while the store is not open holds no background time")
    func deliveryWhileTheStoreIsClosedHoldsNothing() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        let handled = Mutex(false)
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        seams.watchDeliveryHandled = { handled.withLock { $0 = true } }
        seams.stepFailure = { $0 == .openStore ? KnotError.storeBusy : nil }
        let composition = folder.compose(seams: seams)
        let report = try #require(await launch(composition))
        #expect(report.outcome(of: .openStore) == .failed(KnotError.storeBusy.code))
        if case .open = composition.gate.phase { Issue.record("The store opened.") }

        let delivery = WatchDelivery(folder)
        transport.deliver(try delivery.file(intact: true))
        #expect(transport.acknowledgements == [.acknowledgement(delivery.id)])
        await SuiteWait.until("the closed-store delivery handler finishes") { handled.withLock { $0 } }
        #expect(time.events(LiveComposition.watchIngestHold).isEmpty)
        #expect(inboxManifests(folder.locations).count == 1)
    }

    @Test("A kept Watch item after its third checksum mismatch releases its background hold without rescanning")
    func keptWatchItemAfterThirdMismatchReleasesHoldWithoutLooping() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let transport = PhoneTransport()
        let time = WatchIngestTime(folder.locations)
        let handled = Mutex(false)
        var seams = LiveComposition.Seams.forTests
        seams.watchTransport = transport
        seams.backgroundTime = time
        seams.watchDeliveryHandled = { handled.withLock { $0 = true } }
        let composition = folder.compose(seams: seams)
        _ = try #require(await launch(composition))
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=0", "release inbox=0"])
        time.clear()

        let delivery = WatchDelivery(folder)
        for _ in 1...3 {
            transport.deliver(try delivery.file(intact: false))
        }
        await expectCapture(
            delivery.id, outcome: .failed(KnotError.checksumMismatch.code), in: composition.environment.notes)
        await SuiteWait.until("the third-mismatch Watch delivery handler completes") { handled.withLock { $0 } }
        #expect(inboxManifests(folder.locations).count == 1)
        #expect(!time.isCurrentlyHeld(LiveComposition.watchIngestHold))
        #expect(!(await composition.watchHolds.isHeld))
        #expect(time.events(LiveComposition.watchIngestHold) == ["hold inbox=1", "release inbox=1"])
    }

    @Test("A failed store open strands no holds, and a failed recovery still protects engine-triggered Watch writes")
    func failedStoreOpenAndFailedRecoveryKeepWriteHoldsCorrect() async throws {
        // Part 1: Failed store open — ending a typed capture triggers inbox ingest against a
        // closed store and must neither acquire nor strand a Watch background hold.
        do {
            let folder = LiveFolder()
            defer { folder.remove() }
            let time = WatchIngestTime(folder.locations)
            var seams = LiveComposition.Seams.forTests
            seams.backgroundTime = time
            seams.stepFailure = { $0 == .openStore ? KnotError.storeBusy : nil }
            let composition = folder.compose(seams: seams)
            let report = try #require(await launch(composition))
            #expect(report.outcome(of: .openStore) == .failed(KnotError.storeBusy.code))
            #expect(composition.recoveryLatch.current == .failed)

            let draft = try await typeLine("Synthetic closed-store line", in: composition)
            _ = try await composition.environment.engine.end(draft.captureID)
            // Synchronize on InboxIngest after engine.end's detached scan (or run it directly) so
            // the zero-hold assertion cannot outrun the scan.
            let outcomes = try #require(await composition.ingest?.ingestAllInLaunchOrder())
            #expect(outcomes[draft.captureID] == .kept(KnotError.storeNotOpen.code))
            #expect(!composition.recoveryLatch.hasWatchHolds)
            #expect(time.events(LiveComposition.watchIngestHold).isEmpty)
            #expect(!(await composition.watchHolds.isHeld))
        }

        // Part 2: Store opens but recovery fails — an engine-triggered scan that ingests an
        // earlier Watch file must still hold background time across both the asset move and store
        // ingest write, then release cleanly.
        do {
            let folder = LiveFolder()
            defer { folder.remove() }
            let time = WatchIngestTime(folder.locations)
            let delivery = WatchDelivery(folder)
            let holdAtAssetMove = Mutex<Bool?>(nil)
            let holdAtStoreIngest = Mutex<Bool?>(nil)
            var seams = LiveComposition.Seams.forTests
            seams.backgroundTime = time
            seams.stepFailure = { $0 == .recovery ? KnotError.storeBusy : nil }
            seams.beforeAssetMove = { asset in
                if asset == AssetID(delivery.id) {
                    holdAtAssetMove.withLock { $0 = time.isCurrentlyHeld(LiveComposition.watchIngestHold) }
                }
            }
            seams.beforeStoreIngest = { capture in
                if capture == delivery.id {
                    holdAtStoreIngest.withLock { $0 = time.isCurrentlyHeld(LiveComposition.watchIngestHold) }
                }
            }
            let composition = folder.compose(seams: seams)
            // Begin an inbox-backed typed capture before launch opens the store; when ended after
            // recovery fails, the engine triggers an inbox scan that ingests the Watch file.
            let draft = try await typeLine("Synthetic line after failed recovery", in: composition)
            let report = try #require(await launch(composition))
            #expect(report.outcome(of: .openStore) == .done)
            #expect(report.outcome(of: .recovery) == .failed(KnotError.storeBusy.code))

            try delivery.placeInInbox()
            _ = try await composition.environment.engine.end(draft.captureID)
            await expectCapture(delivery.id, outcome: .stored, in: composition.environment.notes)
            await SuiteWait.until("the engine-triggered inbox scan completes and releases its holds") {
                inboxManifests(folder.locations).isEmpty
                    && !time.isCurrentlyHeld(LiveComposition.watchIngestHold)
            }
            #expect(holdAtAssetMove.withLock { $0 } == true)
            #expect(holdAtStoreIngest.withLock { $0 } == true)
            #expect(!time.isCurrentlyHeld(LiveComposition.watchIngestHold))
            #expect(!(await composition.watchHolds.isHeld))
        }
    }
}

/// One-shot async gate that pauses a task without blocking any thread and never loses a resume.
private final class PauseGate: Sendable {
    private struct State {
        var resumed = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    func wait() async {
        await withCheckedContinuation { continuation in
            let shouldResume = state.withLock { state -> Bool in
                if state.resumed { return true }
                state.continuation = continuation
                return false
            }
            if shouldResume { continuation.resume() }
        }
    }

    func resume() {
        let continuation = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.resumed = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }
}

/// The background time the Watch tests give the composition: each hold and release by name,
/// with how many manifests `Inbox/` held at that moment.
private final class WatchIngestTime: BackgroundTimeHold {
    private let locations: StoreLocations
    private let log = Mutex<[(name: String, event: String)]>([])

    init(_ locations: StoreLocations) { self.locations = locations }

    func events(_ name: String) -> [String] {
        log.withLock { $0.filter { $0.name == name }.map(\.event) }
    }

    func clear() {
        log.withLock { $0.removeAll() }
    }

    func isCurrentlyHeld(_ name: String) -> Bool {
        log.withLock { entries in
            var depth = 0
            for entry in entries where entry.name == name {
                if entry.event.hasPrefix("hold ") { depth += 1 }
                if entry.event.hasPrefix("release ") { depth -= 1 }
            }
            return depth > 0
        }
    }

    func hold(_ name: String) async -> any BackgroundTimeRelease {
        note("hold", name)
        return Release(name: name, time: self)
    }

    fileprivate func released(_ name: String) async {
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

    func manifest() -> CaptureManifest {
        CaptureManifest(
            captureID: id, kind: .voice,
            origin: CaptureOrigin(source: .device(deviceID), surface: .watch),
            launchID: launchID, startedAt: endedAt.addingTimeInterval(-2), endedAt: endedAt,
            duration: .seconds(2), placement: .window, revision: 1, payloadByteCount: Int64(audio.count),
            payloadSHA256: sha256)
    }

    func file(intact: Bool) throws -> ReceivedFile {
        let url = folder.container.appending(path: "fixture-\(UUID()).m4a")
        try (intact ? audio : Data(repeating: 8, count: audio.count)).write(to: url)
        return ReceivedFile(url: url, manifest: try manifest().encoded())
    }

    func placeInInbox() throws {
        let files = DurableFile(layer: PosixFileLayer(), root: folder.locations.sharedRoot)
        try files.place(audio, at: savedPayload)
        try files.place(try manifest().encoded(), at: folder.locations.inboxManifest(id))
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
