import CryptoKit
import Foundation
import KnotAudio
import KnotCapture
import KnotCleanup
import KnotCore
import KnotExport
import KnotInk
import KnotIntents
import KnotLink
import KnotSpeech
import KnotStore
import KnotSync
import KnotUI
import Synchronization

#if os(macOS)
    import KnotAgent
#endif

/// The live environment of iOS, iPadOS and macOS, and the launch sequence that opens its store
/// (docs/architecture.md §3, §6 and §13). The Watch's is WP-32's.
///
/// It is built at once and opens nothing, so the shell can put its capture surface on screen
/// before any launch step runs. Its store ports go through a `StoreGate`, which answers
/// `store_not_open` until the launch has opened the store, so a capture begun before then goes
/// to `Inbox/` and is ingested at the launch's recovery. Its queue runs no job before recovery
/// has ended. Every module's live entry point is applied in turn, and a port that no package
/// has filled yet stays the unavailable one: `UnavailablePorts` lists them, and a test holds
/// them to the list allowed for the coming milestone.
public final class LiveComposition: Sendable {
    /// Seams for the package tests. A shipping build passes none.
    public struct Seams: Sendable {
        /// The recorder's input instead of the microphone, which refuses in a test anyway.
        public var input: (any AudioInput)?
        /// The transcriber instead of KnotSpeech's.
        public var transcriber: (any Transcriber)?
        /// The cleaner instead of KnotCleanup's.
        public var cleaner: (any Cleaner)?
        /// How long the engine waits for the store, 100 ms in the app.
        public var deadline: StoreDeadline
        /// The migrations the store applies, instead of the schema's own.
        public var migrations: [StoreSchema.Migration]?
        /// The store's kill points.
        public var storeHooks: StoreHooks
        /// Whether the launch asks for the speech model when it is not installed.
        public var installSpeechModel: Bool
        /// The recorder instead of KnotAudio's, set once the audio module is wired.
        public var recorder: (any Recorder)?
        /// Called with each module's name and the environment its live entry point is given,
        /// just before it is called.
        public var wiring: (@Sendable (String, AppEnvironment) -> Void)?
        /// Where the launch state of the suite it is given is kept, instead of that defaults
        /// suite, so that a test leaves nothing in the account's preferences.
        public var launchState: (@Sendable (String) -> any LaunchStateStorage)?
        /// The app's foreground and background events, instead of the system's.
        public var lifecycle: (any Lifecycle)?
        /// The background time held around the store's opening, instead of the system's.
        public var backgroundTime: (any BackgroundTimeHold)?
        /// The speech module's call for the app coming forward, instead of
        /// `KnotSpeechLive.appCameForward`.
        public var speechCameForward: (@Sendable (AppEnvironment) async -> Void)?
        /// Called once the composition has ingested and woken the queue for an event of the app
        /// coming forward, so that a test knows the event's work is done.
        public var cameForwardHandled: (@Sendable () -> Void)?
        /// The error a launch step fails with before its work, for the tests of a step's failure.
        public var stepFailure: (@Sendable (LaunchStep) -> KnotError?)?
        /// The device-only install identity, instead of the app's Keychain.
        public var installIdentity: (any InstallIdentity)?
        public var watchTransport: (any LinkTransport)?
        public var processingBackgroundRunner: (any BackgroundRunner)?
        /// Internal test hooks for deterministic Watch delivery and recovery ordering tests.
        var watchDeliveryHandled: (@Sendable () -> Void)?
        var watchDeliveryWaitingForScan: (@Sendable () -> Void)?
        var beforeWatchDeliveryHold: (@Sendable () async -> Void)?
        var beforeAssetMove: (@Sendable (AssetID) async -> Void)?
        var beforeStoreIngest: (@Sendable (CaptureID) async -> Void)?
        var afterRecoveryHoldCheck: (@Sendable () async -> Void)?
        var afterRecoveryBeforeCatchUp: (@Sendable () async -> Void)?

        public init(
            input: (any AudioInput)? = nil, transcriber: (any Transcriber)? = nil,
            deadline: StoreDeadline = .standard, migrations: [StoreSchema.Migration]? = nil,
            storeHooks: StoreHooks = StoreHooks(), installSpeechModel: Bool = true, recorder: (any Recorder)? = nil,
            wiring: (@Sendable (String, AppEnvironment) -> Void)? = nil,
            launchState: (@Sendable (String) -> any LaunchStateStorage)? = nil, lifecycle: (any Lifecycle)? = nil,
            backgroundTime: (any BackgroundTimeHold)? = nil, cleaner: (any Cleaner)? = nil,
            speechCameForward: (@Sendable (AppEnvironment) async -> Void)? = nil,
            cameForwardHandled: (@Sendable () -> Void)? = nil,
            stepFailure: (@Sendable (LaunchStep) -> KnotError?)? = nil,
            installIdentity: (any InstallIdentity)? = nil, watchTransport: (any LinkTransport)? = nil,
            processingBackgroundRunner: (any BackgroundRunner)? = nil
        ) {
            self.input = input
            self.transcriber = transcriber
            self.deadline = deadline
            self.migrations = migrations
            self.storeHooks = storeHooks
            self.installSpeechModel = installSpeechModel
            self.recorder = recorder
            self.wiring = wiring
            self.launchState = launchState
            self.lifecycle = lifecycle
            self.backgroundTime = backgroundTime
            self.cleaner = cleaner
            self.speechCameForward = speechCameForward
            self.cameForwardHandled = cameForwardHandled
            self.stepFailure = stepFailure
            self.installIdentity = installIdentity
            self.watchTransport = watchTransport
            self.processingBackgroundRunner = processingBackgroundRunner
        }
    }

    public let configuration: LiveConfiguration
    public let seams: Seams
    /// Where the store sits, or `nil` when the build's configuration names no usable place.
    public let locations: StoreLocations?
    /// Why `locations` is `nil`.
    public let locationsError: KnotError?
    public let environment: AppEnvironment
    public let gate: StoreGate
    public let timings: SignpostTimings
    public let launchID: LaunchID
    private let launchDeviceID: Mutex<DeviceID>
    /// The store's device ID once open, or the ID kept in launch state before then.
    public var deviceID: DeviceID { launchDeviceID.withLock { $0 } }
    /// The named defaults suite of this store's launch state: the breaker's marks and the
    /// device ID. It is named for the store's folder, so that two builds that share a bundle ID
    /// and keep their stores apart, as two worktrees' development builds on one Mac do, never
    /// share a breaker.
    public let launchStateSuite: String
    /// The background time held around the store's opening.
    let backgroundTime: any BackgroundTimeHold
    /// Ref-counted background-time coordinator shared across Watch delivery, recovery, and
    /// inbox-ingest writes so every Watch write runs under an active hold with no duplicate OS
    /// tasks or leaked tokens.
    let watchHolds: WatchIngestHolds
    /// The launch state, kept in `launchStateSuite`.
    let launchState: any LaunchStateStorage
    let clock: any WallClock
    let ids: any IDGenerator
    let layer: any FileLayer
    let gatedQueue: LaunchGatedQueue?
    let captureEngine: StandardCaptureEngine?
    /// Whether this launch's recovery has run, which decides when `Inbox/`'s items of earlier
    /// launches may be ingested.
    let recoveryLatch: RecoveryLatch
    let ingest: InboxIngest?
    let phoneWatchLink: PhoneWatchLink?
    let processingBackgroundRunner: (any BackgroundRunner)?
    let foregroundSaves: ForegroundRecordingSaves?
    private let sequence = LaunchSequenceBox()
    /// The name of the background time held around an ingest of a file from the Watch.
    static let watchIngestHold = "knot.watch.ingest"

    /// - Parameter shell: the ports the app shell implements. They are in the environment before
    ///   any module's live entry point is called, since a module may keep what it reads then:
    ///   the recorder keeps the shell's `CueEmitter`, and gives the live cue itself.
    public init(configuration: LiveConfiguration, shell: ShellPorts = ShellPorts(), seams: Seams = Seams()) {
        self.configuration = configuration
        self.seams = seams
        let clock = SystemWallClock()
        let ids = SystemIDGenerator(clock: clock)
        let layer = PosixFileLayer()
        let gate = StoreGate()
        let timings = SignpostTimings()
        self.clock = clock
        self.ids = ids
        self.layer = layer
        self.gate = gate
        self.timings = timings
        self.launchID = ids.make()
        let backgroundTime = seams.backgroundTime ?? SystemBackgroundTime()
        self.backgroundTime = backgroundTime
        let watchHolds = WatchIngestHolds(backgroundTime, name: Self.watchIngestHold)
        self.watchHolds = watchHolds
        #if os(iOS)
            self.processingBackgroundRunner = seams.processingBackgroundRunner ?? UIKitBackgroundRunner()
        #else
            self.processingBackgroundRunner = seams.processingBackgroundRunner
        #endif
        let foregroundSaves = processingBackgroundRunner.map { _ in ForegroundRecordingSaves() }
        self.foregroundSaves = foregroundSaves

        var environment = AppEnvironment.unavailable
        environment.clock = clock
        environment.ids = ids
        environment.gates = MilestoneGates(level: configuration.milestoneLevel)
        environment = shell.apply(to: environment)
        // The app's foreground and background events (docs/architecture.md §5), which the launch
        // sequence wires to the modules' calls for the app coming forward.
        environment.lifecycle = seams.lifecycle ?? shell.lifecycle ?? SystemLifecycle()

        let locations: StoreLocations
        do throws(KnotError) {
            if let refusal = configuration.refusal { throw refusal }
            locations = try StoreLocations.resolve(
                flavour: configuration.flavour, platform: configuration.platform,
                appContainer: configuration.appContainer, appGroup: configuration.appGroup,
                devStoreFolder: configuration.devStoreFolder, environment: configuration.environment)
            // The folders that hold the store's roots, as an app's container is there before
            // the store: a capture before the store opens writes its item under one of them.
            for root in Set([locations.storeRoot, locations.sharedRoot]) {
                try? FileManager.default.createDirectory(
                    at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
        } catch {
            KnotLog(.app).failure(error, "launch_no_store_locations")
            // No store place: the store's ports answer with the place's own code, as a store
            // that failed to open answers with its, and so does a capture, which nothing can
            // keep: a milestone build whose group container is missing shows its true code.
            gate.fail(error)
            environment.notes = GatedNoteStore(gate: gate, timings: timings)
            environment.assets = GatedAssetStore(gate: gate)
            environment.settings = GatedSettingsStore(gate: gate)
            environment.fetcher = GatedAssetFetcher(gate: gate)
            environment.engine = RefusingCaptureEngine(error: error)
            // No store and no `Inbox/`: nothing is captured, so no ID is kept either.
            self.launchDeviceID = Mutex(ids.make())
            let noStore = "\(configuration.launchStateSuitePrefix).store.none"
            self.launchStateSuite = noStore
            self.launchState = seams.launchState?(noStore) ?? DefaultsLaunchState(suiteName: noStore)
            self.locations = nil
            self.locationsError = error
            self.gatedQueue = nil
            self.captureEngine = nil
            self.recoveryLatch = RecoveryLatch()
            self.ingest = nil
            self.phoneWatchLink = nil
            self.environment = Self.wireModules(environment, gate: gate, seams: seams)
            sequence.make(for: self)
            return
        }
        self.locations = locations
        self.locationsError = nil
        let launchStateSuite = Self.launchStateSuite(
            settingsSuite: configuration.launchStateSuitePrefix, storeRoot: locations.storeRoot)
        self.launchStateSuite = launchStateSuite
        let launchState = seams.launchState?(launchStateSuite) ?? DefaultsLaunchState(suiteName: launchStateSuite)
        self.launchState = launchState
        let deviceID = DeviceIdentity(storage: launchState).current(ids: ids)
        self.launchDeviceID = Mutex(deviceID)

        environment.notes = GatedNoteStore(gate: gate, timings: timings)
        environment.assets = GatedAssetStore(gate: gate)
        environment.settings = GatedSettingsStore(gate: gate)
        environment.fetcher = GatedAssetFetcher(gate: gate)
        seams.wiring?("KnotAudio", environment)
        environment = KnotAudioLive.wire(
            environment, locations: locations, input: seams.input ?? MicrophoneInput(),
            recordingState: Self.recordingDefaults(configuration, locations: locations, localSuite: launchStateSuite),
            wrapRecordingState: shell.wrapRecordingState)
        if let recorder = seams.recorder { environment.recorder = recorder }
        seams.wiring?("KnotSpeech", environment)
        environment = KnotSpeechLive.wire(environment)
        if let transcriber = seams.transcriber { environment.transcriber = transcriber }
        seams.wiring?("KnotCleanup", environment)
        environment = KnotCleanupLive.wire(environment)
        if let cleaner = seams.cleaner { environment.cleaner = cleaner }

        let gatedQueue = LaunchGatedQueue()
        environment.queue = gatedQueue
        let launch = launchID
        let recoveryLatch = RecoveryLatch()
        self.recoveryLatch = recoveryLatch
        let ingestBox = WeakIngestBox()
        let ensureHoldForWrite: @Sendable () async -> Void = {
            guard let ingest = ingestBox.value else { return }
            await watchHolds.ensureHeldForScan(recoveryLatch: recoveryLatch, ingest: ingest)
        }
        let ingestNotes = GatedNoteStore(
            gate: gate, timings: timings, beforeWrite: ensureHoldForWrite, beforeIngest: seams.beforeStoreIngest)
        let ingestAssets = GatedAssetStore(
            gate: gate, beforeWrite: ensureHoldForWrite, beforeMove: seams.beforeAssetMove)
        let ingest = InboxIngest(
            notes: ingestNotes, assets: ingestAssets, recorder: environment.recorder, queue: gatedQueue,
            clock: clock, launchID: launchID, locations: locations, layer: layer,
            holds: { [recoveryLatch] manifest in recoveryLatch.holds(manifest, launch: launch) })
        ingestBox.set(ingest)
        // A Watch file can wake the app in the background. Its ingest holds background time, so
        // that iOS does not suspend the app between the store's writes. The hold comes after the
        // guard: a delivery the store cannot take yet stays in `Inbox/` and holds nothing. If
        // recovery has not ended yet, the hold is handed to `recoveryLatch` so it stays held
        // across recovery and its catch-up scan. If another inbox scan is already in flight, wait
        // until that scan and its rescan finish before releasing the hold.
        let watchDeliveryHandled = seams.watchDeliveryHandled
        let watchDeliveryWaitingForScan = seams.watchDeliveryWaitingForScan
        let beforeWatchDeliveryHold = seams.beforeWatchDeliveryHold
        let receive: @Sendable (CaptureID) async -> Void = { capture in
            defer { watchDeliveryHandled?() }
            guard case .open = gate.phase, recoveryLatch.acceptsWatchHold else { return }
            await beforeWatchDeliveryHold?()
            let held = await watchHolds.acquire()
            switch recoveryLatch.handOffOrIngest(held) {
            case .handedOff:
                return
            case .abandoned:
                await held.release()
                return
            case .ingestNow:
                if await ingest.ingest(capture) == .alreadyRunning {
                    watchDeliveryWaitingForScan?()
                    _ = await ingest.ingestAllInLaunchOrder()
                }
                await held.release()
            }
        }
        if let transport = seams.watchTransport {
            self.phoneWatchLink = KnotLinkLive.wire(
                locations: locations, layer: layer, transport: transport, ingest: receive)
        } else {
            #if os(iOS)
                self.phoneWatchLink = KnotLinkLive.wire(locations: locations, layer: layer, ingest: receive)
            #else
                self.phoneWatchLink = nil
            #endif
        }
        // This engine owns captures that start before the store opens. It keeps their session
        // state for the whole launch. Its initializer takes a fixed origin, so a rotated ID
        // reaches it on the next launch.
        let engine = StandardCaptureEngine(
            notes: environment.notes, assets: environment.assets, recorder: environment.recorder, queue: gatedQueue,
            clock: clock, ids: ids, deviceID: deviceID, launchID: launchID, locations: locations, layer: layer,
            deadline: seams.deadline, ingest: ingest, transcriber: environment.transcriber,
            recordingState: environment.recordingState, cues: environment.cues,
            recordingActivity: shell.recordingActivity, lifecycle: environment.lifecycle,
            foregroundSaves: foregroundSaves)
        self.captureEngine = engine
        environment.engine = TimedCaptureEngine(inner: engine, timings: timings)
        self.gatedQueue = gatedQueue
        self.ingest = ingest
        self.environment = Self.wireModules(
            environment, gate: gate, seams: seams, syncContainer: configuration.syncContainerIdentifier)
        sequence.make(for: self)
    }

    /// The live entry points of the modules whose ports need nothing that only the composition
    /// knows. Each returns the environment it is given until its package fills it in, so those
    /// packages wire themselves in without editing this folder.
    ///
    /// KnotIntents comes last, after every module that fills a port: it registers the
    /// environment it is given for the intents, so that environment must be the composition's
    /// own, which a module wired after it would change (WP-22, row 22e).
    private static func wireModules(
        _ environment: AppEnvironment, gate: StoreGate, seams: Seams, syncContainer: String? = nil
    ) -> AppEnvironment {
        var environment = environment
        func wire(_ name: String, _ entry: (AppEnvironment) -> AppEnvironment) {
            seams.wiring?(name, environment)
            environment = entry(environment)
        }
        wire("KnotStore", KnotStoreLive.wire)
        environment.notifier = GatedProcessNotifier(gate: gate, bootstrap: environment.notifier)
        wire("KnotCapture", KnotCaptureLive.wire)
        wire("KnotInk", KnotInkLive.wire)
        wire("KnotSync") { environment in
            KnotSyncLive.wire(environment, containerIdentifier: syncContainer) { () throws(KnotError) in
                try gate.ports().opened.sync
            }
        }
        wire("KnotExport", KnotExportLive.wire)
        wire("KnotUI", KnotUILive.wire)
        #if os(iOS)
            wire("KnotLink", KnotLinkLive.wire)
        #endif
        #if os(macOS)
            wire("KnotAgent", KnotAgentLive.wire)
        #endif
        wire("KnotIntents", KnotIntentsLive.wire)
        return environment
    }

    /// iOS extensions read the app group's suite, which the build also uses for settings.
    /// The Mac uses the per-store suite, as do builds without an app group.
    private static func recordingDefaults(
        _ configuration: LiveConfiguration, locations: StoreLocations, localSuite: String
    ) -> sending UserDefaults? {
        if configuration.platform != .macOS, locations.hasAppGroup,
            let shared = UserDefaults(suiteName: configuration.settingsSuite)
        {
            return shared
        }
        return UserDefaults(suiteName: localSuite)
    }

    /// The suite of the launch state of the store at `storeRoot`: the app-local prefix, then
    /// `.store.` and the first 16 hexadecimal digits of the SHA-256 of the store folder's real
    /// path. The name holds nothing but that digest, and a path written with `/private` in front
    /// names the same suite, since the folder that holds the store exists by then.
    static func launchStateSuite(settingsSuite prefix: String, storeRoot: URL) -> String {
        let real = storeRoot.deletingLastPathComponent().resolvingSymlinksInPath()
            .appending(path: storeRoot.lastPathComponent).path
        let digest = SHA256.hash(data: Data(real.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(prefix).store.\(digest)"
    }

    /// The launch sequence of this composition, which the shell starts once its capture
    /// surface is on screen.
    public var launch: LaunchSequence { sequence.value }

    /// Runs the launch sequence, once: a second call waits for the first and returns its report.
    public func runLaunchSequence() async -> LaunchReport {
        await launch.run()
    }

    /// Adopts the database's ID before publishing the store or letting recovery see its ports.
    func publishStore(_ opened: OpenedStore) {
        let authoritativeID = opened.database.deviceID
        if authoritativeID != deviceID {
            DeviceIdentity(storage: launchState).adopt(authoritativeID)
            launchDeviceID.withLock { $0 = authoritativeID }
            KnotLog(.app).log(.notice, "launch_device_id_from_store")
        }
        // The queue runs only the jobs owned by this device (docs/architecture.md §11).
        let lifecycle = environment.lifecycle
        let managesBackgroundProcessing = processingBackgroundRunner != nil
        gatedQueue?.install(
            StandardProcessingQueue(
                notes: environment.notes, assets: environment.assets, transcriber: environment.transcriber,
                cleaner: environment.cleaner, clock: clock, ids: ids, device: authoritativeID,
                autoDrain: StraightThroughRunner(),
                autoDrainWhen: { !managesBackgroundProcessing || lifecycle.isInForeground },
                foregroundSaves: foregroundSaves))
        gate.open(.init(opened: opened))
    }

    /// What the view models need to know of this device and this build: the current device ID and whether
    /// the build can sync, which it cannot until a package fills the sync engine and the build's
    /// `sync` gate is open.
    public var uiContext: UIContext {
        let canSync = environment.gates.isOpen(.sync) && !(environment.sync is UnavailableSyncEngine)
        // Whether the device is signed in to iCloud is the sync engine's to say, WP-16's.
        return UIContext(thisDevice: deviceID, sync: canSync ? .available(signedInToICloud: false) : .notInThisBuild)
    }

    /// The diagnostics exporter of this composition.
    public var diagnostics: DiagnosticsExporter { DiagnosticsExporter(composition: self) }
}

/// The engine of a build with no store place: every capture is refused with the place's code,
/// since neither the store nor `Inbox/` has anywhere to be. The surface keeps the text and says
/// that it could not save (docs/product-spec.md §4.4).
struct RefusingCaptureEngine: CaptureEngine {
    let error: KnotError

    func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState { throw error }

    func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState {
        throw error
    }

    func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw error }

    func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState { throw error }

    func states() -> AsyncStream<CaptureState> { AsyncStream { $0.finish() } }

    func live(_ capture: CaptureID) -> AsyncStream<LiveCaptureEvent> { AsyncStream { $0.finish() } }

    func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
        -> RecordingPressOutcome
    {
        throw error
    }
}

/// Holds the items of earlier launches in `Inbox/` until this launch's recovery runs, and for
/// the whole launch when the breaker skips recovery (docs/architecture.md §13): an item that
/// killed ingest twice is then not ingested again in this launch, whoever asks, the engine
/// included, which ingests `Inbox/` as soon as a capture ends on that path. This launch's own
/// items are never held.
///
/// It also says when an event of the app coming forward may ingest: only once recovery has
/// ended, so that no event takes an earlier launch's item ahead of recovery, whose own ingest
/// runs between recovering the recordings and finishing the open captures (§5). An event that
/// comes before is answered when recovery ends, once.
final class RecoveryLatch: Sendable {
    enum Phase: Sendable {
        /// Recovery has not begun: its own ingest takes the earlier launches' items.
        case notYet
        /// Recovery runs: its own ingest may take them.
        case ran
        /// Recovery has ended: any ingest may take them, an event's included.
        case ended
        /// The breaker skipped recovery in this launch.
        case skippedByBreaker
        /// Recovery failed without completing; no catch-up scan will run.
        case failed
    }

    enum WatchEventDisposition: Sendable {
        case ingestNow
        case handedOff
        case abandoned
    }

    private struct State {
        var phase = Phase.notYet
        /// An event came before recovery ended, and ingested nothing.
        var eventWaits = false
        /// Background-time holds acquired by Watch deliveries that arrived before recovery ended.
        var watchHolds: [any BackgroundTimeRelease] = []
    }

    private let state = Mutex(State())

    var current: Phase { state.withLock { $0.phase } }

    /// Whether an event came before recovery ended and waits for `end()` to answer it.
    var eventWaits: Bool { state.withLock { $0.eventWaits } }

    /// Whether recovery currently holds any Watch background-time tokens handed off to it.
    var hasWatchHolds: Bool { state.withLock { !$0.watchHolds.isEmpty } }

    /// Whether a Watch delivery should acquire a background-time hold (false once recovery has
    /// failed or been skipped by the breaker).
    var acceptsWatchHold: Bool {
        state.withLock {
            switch $0.phase {
            case .notYet, .ran, .ended: true
            case .skippedByBreaker, .failed: false
            }
        }
    }

    func recoveryRuns() { state.withLock { $0.phase = .ran } }

    /// Marks recovery skipped or failed, returning any handed-off Watch holds so the caller
    /// releases them immediately.
    func finishWithoutRecovery(skippedByBreaker: Bool) -> [any BackgroundTimeRelease] {
        state.withLock { state in
            state.phase = skippedByBreaker ? .skippedByBreaker : .failed
            state.eventWaits = false
            let holds = state.watchHolds
            state.watchHolds = []
            return holds
        }
    }

    /// Marks recovery ended, returning whether an event waits for catch-up and every Watch
    /// background-time hold handed off before recovery finished.
    func end() -> (eventWaits: Bool, watchHolds: [any BackgroundTimeRelease]) {
        state.withLock { state in
            state.phase = .ended
            let result = (state.eventWaits, state.watchHolds)
            state.eventWaits = false
            state.watchHolds = []
            return result
        }
    }

    /// Atomically decides whether a Watch delivery that just acquired `hold` ingests now,
    /// hands its hold to recovery/catch-up, or must release it immediately.
    func handOffOrIngest(_ hold: any BackgroundTimeRelease) -> WatchEventDisposition {
        state.withLock { state in
            switch state.phase {
            case .ended:
                return .ingestNow
            case .notYet, .ran:
                state.eventWaits = true
                state.watchHolds.append(hold)
                return .handedOff
            case .skippedByBreaker, .failed:
                return .abandoned
            }
        }
    }

    /// Adopts a background-time hold taken by an in-flight recovery inbox scan so `LaunchSequence`
    /// releases it when recovery completes, fails, or is skipped, without forcing an extra catch-up.
    func adoptWatchHold(_ hold: any BackgroundTimeRelease) -> Bool {
        state.withLock { state in
            switch state.phase {
            case .notYet, .ran:
                state.watchHolds.append(hold)
                return true
            case .ended, .skippedByBreaker, .failed:
                return false
            }
        }
    }

    /// Whether an event may ingest now. Before recovery has ended it may not, and the event is
    /// kept for `end()` to answer: the two are one step under the lock, so no event falls
    /// between them.
    func ingestsOnEvent() -> Bool {
        state.withLock { state in
            if state.phase == .ended { return true }
            if state.phase == .notYet || state.phase == .ran { state.eventWaits = true }
            return false
        }
    }

    /// The code an item is kept with, or `nil` when it may be ingested now.
    func holds(_ manifest: CaptureManifest, launch: LaunchID) -> ErrorCode? {
        guard manifest.launchID != launch else { return nil }
        switch current {
        case .ran, .ended, .failed: return nil
        // Recovery runs next and ingests the item; a run of ingest before it stops there.
        case .notYet: return KnotError.storeNotOpen.code
        // The step died twice: the code of a step that did, as for a job.
        case .skippedByBreaker: return KnotError.jobDiedTwice.code
        }
    }
}

/// The ports an app shell implements, which the composition puts in the environment before it
/// wires any module (docs/architecture.md §5): the cues, where an Open intent lands, and the Live
/// Activity's port on iPhone and iPad. A port the shell leaves out stays the unavailable one.
public struct ShellPorts: Sendable {
    public var cues: (any CueEmitter)?
    public var surfaces: (any SurfaceRouter)?
    public var recordingActivity: (any RecordingActivity)?
    public var lifecycle: (any Lifecycle)?
    public var wrapRecordingState: (@Sendable (any RecordingStateStore) -> any RecordingStateStore)?

    public init(
        cues: (any CueEmitter)? = nil, surfaces: (any SurfaceRouter)? = nil,
        recordingActivity: (any RecordingActivity)? = nil, lifecycle: (any Lifecycle)? = nil,
        wrapRecordingState: (@Sendable (any RecordingStateStore) -> any RecordingStateStore)? = nil
    ) {
        self.cues = cues
        self.surfaces = surfaces
        self.recordingActivity = recordingActivity
        self.lifecycle = lifecycle
        self.wrapRecordingState = wrapRecordingState
    }

    func apply(to environment: AppEnvironment) -> AppEnvironment {
        var environment = environment
        if let cues { environment.cues = cues }
        if let surfaces { environment.surfaces = surfaces }
        if let recordingActivity { environment.recordingActivity = recordingActivity }
        return environment
    }
}

/// Holds the launch sequence, which needs the composition it belongs to.
private final class LaunchSequenceBox: Sendable {
    private let stored = Mutex<LaunchSequence?>(nil)

    func make(for composition: LiveComposition) {
        stored.withLock { $0 = LaunchSequence(composition: composition) }
    }

    var value: LaunchSequence {
        stored.withLock { $0! }  // Set in the composition's initialiser, before anyone can ask.
    }
}

/// Weak reference to `InboxIngest` for write-time background-hold guards, avoiding a retain cycle.
private final class WeakIngestBox: Sendable {
    private struct WeakRef {
        weak var value: InboxIngest?
    }

    private let stored = Mutex<WeakRef>(WeakRef())

    func set(_ ingest: InboxIngest) { stored.withLock { $0.value = ingest } }

    var value: InboxIngest? { stored.withLock { $0.value } }
}

/// Ref-counted background-time hold shared across Watch delivery, launch recovery, and inbox
/// ingest writes. Acquires one underlying `BackgroundTimeHold` on 0 -> 1 and releases it once
/// when every issued token has been released.
actor WatchIngestHolds {
    final class Token: BackgroundTimeRelease {
        private let holds: WatchIngestHolds
        private let released = Mutex(false)

        fileprivate init(holds: WatchIngestHolds) {
            self.holds = holds
        }

        func release() async {
            let first = released.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            guard first else { return }
            await holds.releaseOne()
        }
    }

    private let backgroundTime: any BackgroundTimeHold
    private let name: String
    private var activeCount = 0
    private var held: (any BackgroundTimeRelease)?
    private var acquiring: Task<any BackgroundTimeRelease, Never>?

    init(_ backgroundTime: any BackgroundTimeHold, name: String = LiveComposition.watchIngestHold) {
        self.backgroundTime = backgroundTime
        self.name = name
    }

    func acquire() async -> Token {
        activeCount += 1
        if held == nil {
            let task: Task<any BackgroundTimeRelease, Never>
            if let existing = acquiring {
                task = existing
            } else {
                let backgroundTime = self.backgroundTime
                let name = self.name
                let created = Task { await backgroundTime.hold(name) }
                acquiring = created
                task = created
            }
            let release = await task.value
            if acquiring == task {
                acquiring = nil
                if activeCount > 0 {
                    held = release
                } else {
                    await release.release()
                }
            }
        }
        return Token(holds: self)
    }

    /// Ensures a scan-scoped background hold is active before the first asset move or store write
    /// of an inbox scan, even if recovery or a foreground scan started before the Watch handler
    /// acquired its own hold or another short-lived hold is about to release.
    func ensureHeldForScan(recoveryLatch: RecoveryLatch, ingest: InboxIngest) async {
        let token = await acquire()
        if recoveryLatch.adoptWatchHold(token) {
            return
        }
        guard recoveryLatch.current == .ended else {
            await token.release()
            return
        }
        Task {
            _ = await ingest.ingestAllInLaunchOrder()
            await token.release()
        }
    }

    fileprivate func releaseOne() async {
        guard activeCount > 0 else { return }
        activeCount -= 1
        guard activeCount == 0 else { return }
        if let current = held {
            held = nil
            await current.release()
        }
    }
}

extension AppComposition {
    public var attachmentMetadata: (@Sendable (AssetID) async throws(KnotError) -> Asset?)? {
        KnotSyncLive.assetMetadataLookup(environment.sync)
    }
}

public enum ExportAttachmentLookup {
    public static func resolve(
        _ id: AssetID, notes: any NoteStore,
        metadata: (@Sendable (AssetID) async throws(KnotError) -> Asset?)?
    ) async throws(KnotError) -> Asset? {
        if let local = try await notes.asset(id) { return local }
        return try? await metadata?(id)
    }

    public static func downloadIfNeeded(
        _ asset: Asset, files: any AssetStore, fetcher: any AssetFetcher
    ) async {
        if asset.availability == .local, (try? await files.find(asset.id, kind: asset.kind)) != nil { return }
        // A failed fetch is listed in KnotExport's report.
        _ = try? await fetcher.fetch(asset) { _ in }
    }
}
