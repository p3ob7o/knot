import ActivityKit
import AppIntents
import KnotApp
import KnotCore
import KnotIntents
import KnotUI
import Observation
import SwiftUI
import UIKit

#if DEBUG
    import KnotFakes
#endif

/// The shell builds models for capture, the stream, search, Recently Deleted and playback
/// once per launch. The models talk to the environment's ports (docs/architecture.md §6, rule 5).
@MainActor
@Observable
final class Shell {
    private static let surfaces = IOSSurfaceRouter()
    static let cues = IOSCueEmitter()
    private static let process = {
        let app = EnvironmentFactory.app(
            shell: ShellPorts(
                cues: cues, surfaces: surfaces, recordingActivity: LiveRecordingActivity(),
                lifecycle: SystemLifecycle(initiallyInForeground: UIApplication.shared.applicationState == .active),
                wrapRecordingState: { IOSControlRecordingState(store: $0) }))
        // A background launch can start sync before there is a Notes view.
        return (app: app, sync: StreamSyncObservation(app.environment.sync))
    }()
    static var processApp: AppComposition { process.app }
    /// The process's app, from the composition's one call.
    let app: AppComposition
    let capture: NoteViewModel
    let stream: StreamViewModel
    let search: SearchViewModel
    let recentlyDeleted: RecentlyDeletedViewModel
    let player: PlayerViewModel
    #if DEBUG
        private let previewSettings = InMemorySettingsStore()
        private let previewTrackPlayer: FakeAudioPlayer?
    #endif
    /// The screens pushed from Notes.
    var path: [Screen] = []
    var sheet: Sheet?
    var isSearching = false
    var setupRow: SetupRow?
    private(set) var presentsCaptureAtLaunch = true
    private(set) var captureInitialFocus: NoteView.InitialFocus = .capture
    private(set) var deletedNote: NoteViewModel?
    private var deletedNoteRefreshBaseline: Int?
    private(set) var noteDeletionFeedback = 0
    private let sync: StreamSyncObservation
    private let isProcessShell: Bool
    private var preparedLaunch = false

    enum Screen: Hashable {
        case note(NoteID)
        case recentlyDeleted
    }

    enum Sheet: String, Identifiable {
        case capture
        case settings

        var id: Self { self }
    }

    var environment: AppEnvironment { app.environment }
    var context: UIContext { app.context }

    init(
        app: AppComposition? = nil,
        intentDependencies: AppDependencyManager = .shared
    ) {
        if let app {
            self.app = app
            isProcessShell = false
            sync = StreamSyncObservation(app.environment.sync)
        } else {
            self.app = Self.process.app
            isProcessShell = true
            sync = Self.process.sync
        }
        let app = self.app
        let environment = app.environment
        let context = app.context
        capture = NoteViewModel(
            environment: environment, context: context, surface: .app, followsAppendWindow: false,
            announcer: VoiceOverAnnouncer(), fetchAttachmentMetadata: app.attachmentMetadata)
        let applicable: [SetupRow] =
            UIDevice.current.userInterfaceIdiom == .pad ? [.lockScreenControl] : SetupRow.allCases
        let setupSuite = app.live.map { $0.configuration.launchStateSuitePrefix + ".setup" }
        let defaults = setupSuite.flatMap(UserDefaults.init(suiteName:))
        stream = StreamViewModel(
            environment: environment, context: context,
            setupRows: applicable.filter { defaults?.bool(forKey: Self.setupKey($0)) != true },
            onDismissSetupRow: { row in
                if let setupSuite {
                    UserDefaults(suiteName: setupSuite)?.set(true, forKey: Self.setupKey(row))
                }
            })
        search = SearchViewModel(environment: environment, context: context)
        recentlyDeleted = RecentlyDeletedViewModel(environment: environment)
        #if DEBUG
            previewTrackPlayer =
                app.live == nil && ProcessInfo.processInfo.environment["KNOT_PREVIEW_SCROLL_RECORDING"] == "1"
                ? FakeAudioPlayer() : nil
            let scriptedPlayer: (any AudioPlayer)? = previewTrackPlayer
            player = PlayerViewModel(player: scriptedPlayer ?? environment.player)
        #else
            player = PlayerViewModel(player: environment.player)
        #endif
        KnotIntentEnvironment.register(environment, in: intentDependencies)
        #if DEBUG
            // Every UI test's launch (KnotLauncher). UIKit's keyboard animations can start and never
            // report their end, and XCTest then waits a minute for them on every interaction.
            if ProcessInfo.processInfo.arguments.contains("-KnotWithoutAnimations") {
                UIView.setAnimationsEnabled(false)
            }
        #endif
    }

    /// Starts the launch sequence, once, when the capture surface is on screen. Typing never
    /// waits for it: until the store opens, a capture goes to `Inbox/`. It runs in a task of
    /// its own, so a screen pushed over the surface does not cancel it.
    func startLaunchSequence() {
        guard launch == nil else { return }
        if isProcessShell { ProcessLaunchTrace.shared.record(.launchSequenceStarted) }
        let app = app
        launch = Task {
            #if DEBUG
                if app.live == nil, ProcessInfo.processInfo.environment["KNOT_PREVIEW_LATE_CAPTURE"] == "1" {
                    await injectPreviewArrival(into: app.environment)
                }
                if let previewTrackPlayer {
                    try? await injectPreviewRecordingNote(into: app.environment, player: previewTrackPlayer)
                }
            #endif
            _ = await app.runLaunchSequence()
        }
    }

    @ObservationIgnored private var launch: Task<Void, Never>?

    private nonisolated static func setupKey(_ row: SetupRow) -> String {
        "knot.setup.dismissed.\(row.rawValue)"
    }

    func captureAppeared() {
        if isProcessShell { ProcessLaunchTrace.shared.record(.captureAppeared) }
        presentsCaptureAtLaunch = false
        startLaunchSequence()
    }

    /// Opens the capture sheet on a blank page, or on the recording that runs.
    func showCapture() {
        deletedNote?.dismissUndo()
        if sheet != .capture {
            captureInitialFocus = capture.recording == .idle ? .capture : .none
            capture.prepareNewCapture()
        }
        isSearching = false
        sheet = .capture
    }

    /// The record control on Notes: one tap starts a recording in a new note, on the capture
    /// sheet, or stops the one that runs.
    func toggleRecordingFromNotes() {
        deletedNote?.dismissUndo()
        if capture.recording == .idle {
            captureInitialFocus = .none
            if sheet != .capture { capture.prepareNewCapture() }
            isSearching = false
            sheet = .capture
        }
        capture.toggleRecording()
    }

    var syncQuestion: SyncQuestion? {
        switch sync.indicator.status {
        case .paused(.accountChanged): return .accountChanged
        case .paused(.zoneRemoved(let reason)): return .zoneRemoved(reason)
        default: return nil
        }
    }

    var isRestoringStream: Bool {
        sync.indicator.isVisible(hasRows: !stream.rows.isEmpty)
    }

    func answer(_ question: SyncQuestion, _ answer: SyncAnswer) {
        Task { await environment.sync.answer(question, answer) }
    }

    func prepareLaunch(_ destination: SurfaceDestination?) {
        guard !preparedLaunch else { return }
        preparedLaunch = true
        switch destination {
        case .search:
            presentsCaptureAtLaunch = false
            isSearching = true
        case .note(let id):
            presentsCaptureAtLaunch = false
            path = [.note(id)]
        default:
            sheet = .capture
        }
    }

    func connect(_ destination: SurfaceDestination?) async {
        prepareLaunch(destination ?? Self.surfaces.takePending())
        if !presentsCaptureAtLaunch { startLaunchSequence() }
        await Self.surfaces.attach { [weak self] destination in await self?.navigate(destination) }
    }

    static func destination(for url: URL) -> SurfaceDestination? {
        let scheme = LiveConfiguration.currentFlavour() == .milestone ? "knot" : "knot-dev"
        return IOSDeepLink.destination(url, scheme: scheme)
    }

    static func open(_ destination: SurfaceDestination) async {
        await surfaces.open(destination)
    }

    private func navigate(_ destination: SurfaceDestination) async {
        switch destination {
        case .capture:
            path = []
            showCapture()
        case .search, .note:
            if sheet == .capture {
                capture.endCapture()
                await capture.settle()
                guard capture.fieldText.isEmpty else { return }
            }
            presentsCaptureAtLaunch = false
            sheet = nil
            path = []
            if case .note(let id) = destination { path = [.note(id)] }
            isSearching = destination == .search
            startLaunchSequence()
        case .sketch:
            // WP-35 owns the canvas.
            break
        }
    }

    func dismissCapture() {
        capture.endCapture()
        Task {
            await capture.settle()
            if capture.fieldText.isEmpty { sheet = nil }
        }
    }

    func captureDismissed() {
        Task {
            await capture.settle()
            if !capture.fieldText.isEmpty {
                showCapture()
            } else if sheet != .capture {
                // The finished note leaves with the sheet, so the next one starts blank.
                capture.prepareNewCapture()
            }
        }
    }

    func settingsModel() -> SettingsViewModel {
        var environment = environment
        #if DEBUG
            if app.live == nil { environment.settings = previewSettings }
        #endif
        return SettingsViewModel(
            environment: environment, context: context,
            platform: UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone,
            liveActivitiesEnabled: ActivityAuthorizationInfo().areActivitiesEnabled)
    }

    func showRecentlyDeleted() {
        sheet = nil
        path = [.recentlyDeleted]
    }

    func copyNote(_ id: NoteID) {
        Task {
            guard let text = try? await stream.shareableText(of: id) else { return }
            UIPasteboard.general.string = text
        }
    }

    enum RecentlyDeletedObservation: Equatable {
        case settings
        case undo(NoteID)
    }

    func deleteNote(_ id: NoteID) {
        Task { await performDeleteNote(id) }
    }

    func performDeleteNote(_ id: NoteID) async {
        let model = await stream.deleteNote(id)
        if model.isClosed {
            recordDeletedNote(model, popOpenNote: false)
        } else if model.problem != nil {
            deletedNote = model
            deletedNoteRefreshBaseline = nil
        }
    }

    func noteDeleted(_ model: NoteViewModel) {
        recordDeletedNote(model, popOpenNote: true)
    }

    private func recordDeletedNote(_ model: NoteViewModel, popOpenNote: Bool) {
        noteDeletionFeedback &+= 1
        recentlyDeleted.invalidatePendingReads()
        deletedNoteRefreshBaseline = recentlyDeleted.refreshCount
        deletedNote = model
        if popOpenNote {
            path = []
        } else if case .note(let id) = model.mode {
            path.removeAll { $0 == .note(id) }
        }
        if !search.query.isEmpty { search.setQuery(search.query) }
    }

    var recentlyDeletedObservation: RecentlyDeletedObservation? {
        if sheet == .settings { return .settings }
        if case .deletedNote(let id) = deletedNote?.undoOffer, !path.contains(.recentlyDeleted) {
            return .undo(id)
        }
        return nil
    }

    func reconcileDeletedNote() {
        guard case .deletedNote(let id) = deletedNote?.undoOffer,
            let baseline = deletedNoteRefreshBaseline,
            recentlyDeleted.refreshCount != baseline,
            recentlyDeleted.problem == nil,
            !recentlyDeleted.items.contains(where: { $0.id == .note(id) })
        else { return }
        deletedNote = nil
        deletedNoteRefreshBaseline = nil
    }

    func undoNoteDeletion() {
        guard let deletedNote else { return }
        deletedNote.undo()
        Task {
            await deletedNote.settle()
            if self.deletedNote === deletedNote, !deletedNote.isClosed {
                self.deletedNote = nil
                deletedNoteRefreshBaseline = nil
            }
            if !search.query.isEmpty { search.setQuery(search.query) }
        }
    }

    /// A model for a note opened from the stream. Its field appends to that note (rule 5), until
    /// "New note" makes it a capture surface.
    func noteModel(_ id: NoteID) -> NoteViewModel {
        NoteViewModel(
            environment: environment, context: context, surface: .app, opening: id, followsAppendWindow: false,
            announcer: VoiceOverAnnouncer(), fetchAttachmentMetadata: app.attachmentMetadata)
    }
}

/// Notes is the window's root. The capture surface starts above it, already focused.
struct ShellView: View {
    @Bindable var shell: Shell
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var sceneDelegate: IOSSceneDelegate
    @Environment(\.knotTheme) private var theme

    var body: some View {
        NavigationStack(path: $shell.path) {
            StreamView(
                stream: shell.stream, search: shell.search, showsInlineSearch: false,
                isRestoring: shell.isRestoringStream, openSetupRow: { shell.setupRow = $0 },
                copyNote: shell.copyNote, deleteNote: shell.deleteNote
            ) { id in
                shell.deletedNote?.dismissUndo()
                shell.path.append(.note(id))
            }
            .navigationTitle("Notes")
            .navigationBarTitleDisplayMode(.large)
            .listStyle(.plain)
            .safeAreaInset(edge: .top) {
                VStack(spacing: theme.spacing.regular) {
                    if shell.sheet == nil, shell.capture.recording.isRecording {
                        RecordingNotice(model: shell.capture, show: shell.showCapture)
                            .padding(.horizontal)
                    }
                    if let question = shell.syncQuestion {
                        SyncPresentation(question: question) { shell.answer(question, $0) }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let deleted = shell.deletedNote {
                    if let offer = deleted.undoOffer {
                        UndoCapsule(offer, undo: shell.undoNoteDeletion)
                    } else if let problem = deleted.problem {
                        Banner(problem.message, symbol: "exclamationmark.triangle.fill", role: .failed)
                            .padding(.horizontal)
                    }
                }
            }
            .animation(
                theme.motion.animation(for: .banner, reduceMotion: reduceMotion),
                value: shell.deletedNote?.undoOffer
            )
            .searchable(
                text: Binding(get: { shell.search.query }, set: shell.search.setQuery),
                isPresented: $shell.isSearching
            )
            .toolbar(removing: .search)
            .toolbar {
                PhoneNotesToolbar(
                    openSettings: { shell.sheet = .settings },
                    showRecentlyDeleted: shell.showRecentlyDeleted,
                    showCapture: shell.showCapture, recording: shell.capture.recording,
                    outcome: shell.capture.recordingOutcome, elapsed: { shell.capture.recordingElapsed },
                    toggleRecording: shell.toggleRecordingFromNotes)
            }
            .navigationDestination(for: Shell.Screen.self) { screen in
                switch screen {
                case .note(let id):
                    OpenNoteScreen(
                        model: shell.noteModel(id), player: shell.player,
                        onDelete: shell.noteDeleted)
                case .recentlyDeleted:
                    RecentlyDeletedView(model: shell.recentlyDeleted)
                        .navigationTitle(SettingsRow.recentlyDeleted.title)
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .opacity(shell.presentsCaptureAtLaunch ? 0 : 1)
        .sheet(item: $shell.sheet) { sheet in
            switch sheet {
            case .capture:
                NavigationStack {
                    // A sheet that opens on a recording keeps the keyboard down, even if the
                    // recording start fails before the sheet appears.
                    NoteScreen(
                        model: shell.capture, player: shell.player,
                        initialFocus: shell.captureInitialFocus
                    )
                    .toolbar { CaptureSheetToolbar(showNotes: shell.dismissCapture) }
                }
                .presentationDetents([.large])
                .interactiveDismissDisabled(shell.capture.isEnding)
                .onAppear(perform: shell.captureAppeared)
                .onDisappear(perform: shell.captureDismissed)
            case .settings:
                SettingsScreen(
                    model: shell.settingsModel(), app: shell.app, close: { shell.sheet = nil },
                    recentlyDeleted: shell.showRecentlyDeleted, recentlyDeletedModel: shell.recentlyDeleted
                )
            }
        }
        .transaction { transaction in
            if shell.presentsCaptureAtLaunch { transaction.disablesAnimations = true }
        }
        .sheet(item: $shell.setupRow) { row in
            SetupInstructions(row: row) {
                shell.stream.dismissSetupRow(row)
                shell.setupRow = nil
            }
        }
        .task(id: sceneDelegate.connection) {
            guard let connection = sceneDelegate.connection else { return }
            await shell.connect(connection.destination)
        }
        .onChange(of: shell.recentlyDeleted.refreshCount) { _, _ in
            shell.reconcileDeletedNote()
        }
        .task { await shell.capture.observeRecordings(announceStart: false) }
        .task(id: shell.recentlyDeletedObservation) {
            guard shell.recentlyDeletedObservation != nil else { return }
            await shell.recentlyDeleted.observeStore()
        }
        .sensoryFeedback(.impact(weight: .light), trigger: shell.noteDeletionFeedback)
        .sensoryFeedback(trigger: Shell.cues.pulse) { _, pulse in Shell.cues.feedback(for: pulse) }
    }
}

@MainActor
@Observable
private final class StreamSyncObservation {
    private(set) var indicator = FirstSyncIndicator()
    @ObservationIgnored private var updates: Task<Void, Never>?

    init(_ engine: any SyncEngine) {
        let statuses = engine.statusUpdates()
        updates = Task { [weak self] in
            for await status in statuses { self?.indicator.update(status) }
        }
    }

    deinit { updates?.cancel() }
}

private struct RecordingNotice: View {
    @Environment(\.knotTheme) private var theme
    let model: NoteViewModel
    let show: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let message = message(elapsed: model.recordingElapsed)
            Banner(message, symbol: "mic.fill", role: .recording) {
                Button(action: show) {
                    Text("Show")
                        .frame(minWidth: theme.sizes.hitTarget, minHeight: theme.sizes.hitTarget)
                        .contentShape(.rect)
                }
                .modifier(NoticeActionStyle())
                .accessibilityLabel(Text("\(message), Show"))
                .accessibilityIdentifier("shell.recordingNotice")
            }
            .monospacedDigit()
            .contentShape(.rect)
            .onTapGesture(perform: show)
        }
    }

    private func message(elapsed: Duration?) -> String {
        if let elapsed { return String(localized: "Recording, \(ClockText.of(elapsed))") }
        return String(localized: "Recording")
    }
}

#if DEBUG
    private func injectPreviewRecordingNote(
        into environment: AppEnvironment, player: FakeAudioPlayer
    ) async throws {
        let recording: CaptureID = environment.ids.make()
        let assetID: AssetID = environment.ids.make()
        let stored = try await environment.assets.place(Data([1, 2, 3]), as: assetID, kind: .audio)
        let asset = Asset(
            id: assetID, segmentID: SegmentID(recording), kind: .audio, byteCount: stored.byteCount,
            sha256: stored.sha256, availability: .local)
        let start = environment.clock.now().addingTimeInterval(-120)
        let origin = CaptureOrigin(source: .device(environment.ids.make()), surface: .app)
        let launch: LaunchID = environment.ids.make()
        let note = try await environment.notes.record(
            NewCapture(
                id: recording, kind: .voice, origin: origin, launchID: launch, placement: .newNote,
                startedAt: start, endedAt: start.addingTimeInterval(42), body: .file(asset, duration: .seconds(42)))
        ).noteID
        let segment = SegmentID(recording)
        _ = try await environment.notes.replaceText(
            TextReplacement(
                segment: segment, text: "Synthetic speech follow-up recording.", origin: .edited, writer: .app))
        _ = try await environment.notes.setState(.voice(.ready), of: segment)
        if let file = try await environment.assets.find(assetID, kind: .audio) {
            player.script(file.url, length: .seconds(42))
        }
        for index in 1...64 {
            let date = start.addingTimeInterval(Double(42 + index))
            _ = try await environment.notes.record(
                NewCapture(
                    id: environment.ids.make(), kind: .typed, origin: origin, launchID: launch,
                    placement: .named(note), startedAt: date, endedAt: date,
                    body: .text("Synthetic speech follow-up \(index).")))
        }
    }

    private func injectPreviewArrival(into environment: AppEnvironment) async {
        let end = environment.clock.now().addingTimeInterval(-3600)
        let capture = NewCapture(
            id: environment.ids.make(), kind: .typed,
            origin: CaptureOrigin(source: .device(environment.ids.make()), surface: .app),
            launchID: environment.ids.make(), placement: .window, arrival: .late,
            startedAt: end.addingTimeInterval(-10), endedAt: end, body: .text("A synthetic late arrival"))
        _ = try? await environment.notes.record(capture)
    }
#endif

struct SettingsScreen: View {
    @State var model: SettingsViewModel
    let app: AppComposition
    let close: () -> Void
    let recentlyDeleted: () -> Void
    let recentlyDeletedModel: RecentlyDeletedViewModel
    @State private var detail: SettingsRow?
    @State private var setupRow: SetupRow?

    var body: some View {
        NavigationStack {
            let setup: (() -> Void)? = model.platform == .iPhone ? { setupRow = .actionButton } : nil
            SettingsForm(
                model, actionButtonSetup: setup,
                recentlyDeletedCount: recentlyDeletedModel.isLoaded ? recentlyDeletedModel.items.count : 0
            ) { row in
                if row == .recentlyDeleted { recentlyDeleted() } else { detail = row }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: close) {
                        Label("Close", systemImage: "xmark")
                    }
                    .accessibilityShowsLargeContentViewer {
                        Label("Close", systemImage: "xmark")
                    }
                }
            }
            .task { await model.load() }
            .sheet(item: $setupRow) { row in SetupInstructions(row: row) }
            .navigationDestination(item: $detail) { row in
                switch row {
                case .about: AboutScreen(actions: AboutActions(live: app.live))
                case .exportAll:
                    ExportScreen(
                        model: NotesExport(environment: app.environment, attachmentMetadata: app.attachmentMetadata))
                default: EmptyView()
                }
            }
        }
    }
}

/// A note view, the capture surface among them, whose text is flushed when the app goes to
/// the background and when it ends (docs/product-spec.md §4.1). The flush goes through the
/// model: leaving the app ends the typed capture, and the model saves what the field holds
/// before it ends it. A background task keeps the process running until the model has
/// settled, so the save is not cut short by a suspension.
struct NoteScreen: View {
    @Environment(\.scenePhase) private var scenePhase
    let model: NoteViewModel
    let player: PlayerViewModel
    let initialFocus: NoteView.InitialFocus?
    @State private var share: SegmentShare?
    @State private var shareUnavailable = false
    @Environment(\.timeZone) private var timeZone

    init(model: NoteViewModel, player: PlayerViewModel, initialFocus: NoteView.InitialFocus? = nil) {
        self.model = model
        self.player = player
        self.initialFocus = initialFocus
    }

    var body: some View {
        NoteView(
            model: model, player: player, initialFocus: initialFocus, shareSegment: shareSegment,
            observesRecordings: model.mode != .capture
        )
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { Flush.run(model) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
            Flush.run(model)
        }
        .sheet(item: $share) { share in SegmentShareSheet(share: share) }
        .alert("Couldn’t share the file", isPresented: $shareUnavailable) {
            Button("OK", role: .cancel) {}
        }
    }

    private func shareSegment(_ id: SegmentID) {
        Task {
            do {
                share = try await model.shareFile(id, timeZone: timeZone).map { SegmentShare(id: id, item: $0) }
                shareUnavailable = share == nil
            } catch {
                shareUnavailable = true
            }
        }
    }
}

/// Ends the typed capture of `model` and holds a background task until the model has
/// settled.
@MainActor
enum Flush {
    static func run(_ model: NoteViewModel) {
        model.endCapture()
        let task = BackgroundTask()
        Task {
            await model.settle()
            task.end()
        }
    }
}

/// One background task of the app, ended once: by the flush that began it, or by the system
/// when its time runs out.
@MainActor
final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "knot.flush") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
