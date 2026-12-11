import AppKit
import KnotApp
import KnotCore
import KnotIntents
import KnotUI
import Observation
import SwiftUI

/// What the shell builds once per launch over its composition: the capture surface's model, the
/// stream's and search's, the player, and the model of the note open in the window. Views never
/// touch storage: every model here talks to the environment's ports (docs/architecture.md §6,
/// rule 5).
@MainActor
@Observable
final class Shell {
    /// What the window's detail column shows.
    enum Detail: Hashable {
        /// The capture surface: a new note, or the note it made or recorded last.
        case capture
        /// A note opened from the stream. Its field appends to it (rule 5).
        case note(NoteID)
    }

    let composition: AppComposition
    let capture: NoteViewModel
    let stream: StreamViewModel
    let search: SearchViewModel
    @ObservationIgnored lazy var settingsModel = MacSettings.makeModel(for: self)
    let sidebarDeletion = SidebarNoteDeletion()
    @ObservationIgnored private(set) lazy var recentlyDeleted = RecentlyDeletedUndo.makeModel(environment: environment)
    {
        [weak self] in
        guard let self else { return [] }
        return [capture, openNote, sidebarDeletion.model].compactMap { $0 }
    }
    @ObservationIgnored private lazy var mainWindowLifecycle = MainWindowLifecycle(capture: capture) { [weak self] in
        self?.openNote = nil
        self?.focusedDetail = nil
        self?.detail = .capture
    }
    let player: PlayerViewModel
    let panel: CapturePanel
    let recording: MacCaptureCoordinator
    let surfaces: MacSurfaceRouter
    let cues: MacCues
    var searchRequested = false
    var searchPresented = false
    var showsRecentlyDeleted = false
    var settingsWindowOpen = false
    var settingsShowsRecentlyDeleted = false
    private(set) var syncIndicator = FirstSyncIndicator()
    private var cursor: StoreCursor?
    private var checkingCursor = false
    private var launch: Task<Void, Never>?
    private var observers: [Task<Void, Never>] = []

    var environment: AppEnvironment { composition.environment }
    var isRestoringStream: Bool { syncIndicator.isVisible(hasRows: !stream.rows.isEmpty) }
    var observesRecentlyDeletedInSettings: Bool {
        MacRecentlyDeletedObservation.observesInSettings(
            settingsOpen: settingsWindowOpen,
            settingsSheetOpen: settingsShowsRecentlyDeleted,
            mainWindowSheetOpen: showsRecentlyDeleted)
    }
    var detailModel: NoteViewModel { openNote ?? capture }
    /// True while the note currently shown in the detail column is being deleted.
    var isDeletingDetail: Bool {
        guard let id = sidebarDeletion.deletingNote else { return false }
        return detailModel.mode == .note(id) || detailModel.noteID == id
    }
    var isTestLaunch: Bool {
        #if DEBUG
            ProcessSigns.current.holds(.agent) || ProcessSigns.current.holds(.test)
        #else
            false
        #endif
    }
    private(set) var detail: Detail = .capture
    /// Each change asks for the keyboard focus in the detail column's capture field.
    private(set) var captureFocusRequest = 0
    /// The model of the note in the detail column, while one is open.
    private(set) var openNote: NoteViewModel?
    @ObservationIgnored private(set) var focusedDetail: Detail?

    func captureFocusReady(for target: Detail) {
        guard target == detail else { return }
        focusedDetail = target
    }

    /// Puts the keyboard focus in the detail column's capture field once it takes typing.
    func requestCaptureFocus() {
        captureFocusRequest += 1
    }

    /// Dismisses toolbar search and moves keyboard focus to the detail column's capture field once
    /// it takes typing. Shared by the menu's ⌘N command and NoteView's own New note action.
    func dismissSearchAndFocusCapture() {
        searchRequested = false
        searchPresented = false
        requestCaptureFocus()
    }

    init() {
        let surfaces = MacSurfaceRouter()
        let cues = MacCues()
        self.surfaces = surfaces
        self.cues = cues
        let composition = EnvironmentFactory.app(shell: ShellPorts(cues: cues, surfaces: surfaces))
        self.composition = composition
        let environment = composition.environment
        let context = composition.context
        capture = NoteViewModel(
            environment: environment, context: context, surface: .macWindow, followsAppendWindow: false,
            announcer: VoiceOverAnnouncer(), fetchAttachmentMetadata: composition.attachmentMetadata)
        stream = StreamViewModel(environment: environment, context: context)
        search = SearchViewModel(environment: environment, context: context)
        player = PlayerViewModel(player: environment.player)
        let panelModel = NoteViewModel(
            environment: environment, context: context, surface: .macPanel, followsAppendWindow: false,
            announcer: VoiceOverAnnouncer(), fetchAttachmentMetadata: composition.attachmentMetadata)
        panel = CapturePanel(model: panelModel, openMicrophoneSettings: MacMicrophone.openPrivacySettings)
        let recording = MacCaptureCoordinator(
            panel: panel, environment: environment,
            onboardingDefaults: composition.live.flatMap { UserDefaults(suiteName: $0.configuration.settingsSuite) })
        self.recording = recording
        panel.recordingPhase = { [weak recording] in recording?.panelRecordingPhase ?? .idle }
        recording.mainModel = { [weak self] in self?.detailModel }
        recording.mainDraft = { [weak self] in
            guard let self else { return nil }
            let detail = detailModel
            return detail.fieldText.isEmpty ? nil : detail
        }
        cues.receive = { [weak recording] cue in recording?.cue(cue) }
        KnotIntentEnvironment.register(environment, in: .shared)
    }

    /// Opens a note from the stream in the detail column.
    private var changingNote = false
    private var pendingOpenNote: NoteID?

    func open(_ id: NoteID) {
        if changingNote {
            pendingOpenNote = id
            return
        }
        Task { await openNoteAfterSaving(id) }
    }

    @discardableResult
    func openNoteAfterSaving(_ id: NoteID) async -> Bool {
        if openNote?.mode == .note(id), !changingNote {
            sidebarDeletion.dismiss()
            return true
        }
        guard !changingNote else {
            pendingOpenNote = id
            return false
        }
        changingNote = true
        defer { changingNote = false }
        let opened = await openUnlocked(id)
        await drainPendingOpens()
        return opened
    }

    private func openUnlocked(_ id: NoteID) async -> Bool {
        sidebarDeletion.dismiss()
        if openNote?.mode == .note(id) { return true }
        let outgoing = detailModel
        outgoing.endCapture()
        await outgoing.settle()
        guard captureFinished(outgoing) else {
            pendingOpenNote = nil
            return false
        }
        let model = NoteViewModel(
            environment: composition.environment, context: composition.context, surface: .macWindow, opening: id,
            followsAppendWindow: false, announcer: VoiceOverAnnouncer(),
            fetchAttachmentMetadata: composition.attachmentMetadata)
        openNote = model
        mainWindowLifecycle.trackOpenNote(model)
        focusedDetail = nil
        detail = .note(id)
        return true
    }

    private func drainPendingOpens(ignoring deletedID: NoteID? = nil) async {
        while let requested = pendingOpenNote {
            pendingOpenNote = nil
            if requested == deletedID { continue }
            guard await openUnlocked(requested) else { return }
        }
    }

    func deleteNote(_ id: NoteID) {
        Task { await deleteNoteFromSidebar(id) }
    }

    private func deleteNoteFromSidebar(_ id: NoteID) async {
        guard !changingNote else { return }
        changingNote = true
        defer { changingNote = false }
        let current = detailModel
        await sidebarDeletion.delete(
            id, detail: current, commitEdits: commitFieldEditors,
            closeOpenNote: { [weak self] in self?.closeDeletedOpenNote(current) },
            makeModel: {
                NoteViewModel(
                    environment: environment, context: composition.context, surface: .macWindow, opening: id,
                    followsAppendWindow: false, announcer: VoiceOverAnnouncer())
            })
        if !search.query.isEmpty { search.setQuery(search.query) }
        await drainPendingOpens(ignoring: id)
    }

    /// Ends editing in the main window, so that a title or segment being edited commits before
    /// its note is deleted rather than when its view goes away. Returns `false` if AppKit refuses
    /// to end editing or focus stays in a text editor.
    private func commitFieldEditors() async -> Bool {
        guard let window = MainWindowOpener.window, window.firstResponder is NSTextView else { return true }
        guard window.makeFirstResponder(nil) else { return false }
        // Let SwiftUI observe focus leaving the field editor and enqueue its commit before settle().
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(50))
        return !(window.firstResponder is NSTextView)
    }

    /// The note open in the detail column was deleted here: the column shows a blank capture
    /// surface, and the sidebar keeps the deleted note's undo offer.
    private func closeDeletedOpenNote(_ model: NoteViewModel) {
        guard openNote === model else { return }
        openNote = nil
        mainWindowLifecycle.trackOpenNote(nil)
        focusedDetail = nil
        detail = .capture
        capture.prepareNewCapture()
    }

    func undoSidebarDeletion() {
        guard let model = sidebarDeletion.model else { return }
        model.undo()
        Task {
            await model.settle()
            if sidebarDeletion.model === model, model.undoOffer == nil, model.problem == nil {
                sidebarDeletion.dismiss()
            }
            if !search.query.isEmpty { search.setQuery(search.query) }
        }
    }

    func observeSidebarDeletionUndo() async {
        await sidebarDeletion.observeUndo(using: environment.notes)
    }

    func start() {
        guard launch == nil else { return }
        // Subscribe before launch can publish the stored success date and then start a fetch.
        mainWindowLifecycle.startObservingCapture()
        let syncStatuses = environment.sync.statusUpdates()
        observers = [
            Task { [weak self] in
                for await status in syncStatuses {
                    guard let self else { return }
                    self.syncIndicator.update(status)
                }
            },
            Task { [recording] in await recording.observeStates() },
            Task { [recording] in await recording.observeOutcome() },
            Task { [weak self, panel] in
                await panel.model.observeRecordings(announceStart: false) { id in
                    guard let self else { return true }
                    return self.capture.lastLocalRecording != id && self.openNote?.lastLocalRecording != id
                }
            },
            Task { [weak self, environment] in
                for await _ in environment.notifier.storeChanges() {
                    await self?.checkStore()
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    await self?.checkStore()
                }
            },
        ]
        launch = Task {
            _ = await composition.runLaunchSequence()
            if !isTestLaunch { await recording.loadShortcut() }
            await checkStore()
            if panel.needsHotkey, !isTestLaunch { panel.showTyping() }
        }
    }

    func runLaunchSequence() async {
        start()
        await launch?.value
    }

    func checkStore() async {
        guard !checkingCursor else { return }
        checkingCursor = true
        defer { checkingCursor = false }
        guard let current = try? await environment.notes.cursor(), current != cursor else { return }
        cursor = current
        await stream.load()
        if !search.query.isEmpty { search.setQuery(search.query) }
        await capture.refresh()
        await openNote?.refresh()
        await sidebarDeletion.reconcile(using: environment.notes)
        if panel.isVisible { await panel.model.refresh() }
    }

    func done() {
        if panel.isKey { panel.done() } else { detailModel.endCapture() }
    }

    func newNote() {
        sidebarDeletion.dismiss()
        detailModel.newNote()
        dismissSearchAndFocusCapture()
    }

    /// Clears a capture surface when the main window closes. A live recording stays undisturbed,
    /// and reopening the window after it ends resets the surface.
    func mainWindowClosed() {
        sidebarDeletion.dismiss()
        leave()
        mainWindowLifecycle.windowClosed()
    }

    /// Whether the main window should open automatically at launch. Normal launches stay in the
    /// menu bar; test launches open the main window unless a debug scenario opens Settings alone.
    var presentsMainWindowAtLaunch: Bool {
        #if DEBUG
            isTestLaunch && !debugOpensCommandLineSettings
        #else
            isTestLaunch
        #endif
    }

    func mainWindowWillShow() {
        mainWindowLifecycle.windowWillShow()
    }

    #if DEBUG
        /// The launch argument that gives a debug build one line to enter, for the Mac UI tests,
        /// which never type or click (the orchestrator's ruling on WP-33 PR 1: on the build Mac
        /// a synthesized event can land in another app). A release build honours no such
        /// argument: this code is not in it.
        static let enterLineArgument = "-KnotEnterLine"

        @ObservationIgnored private var enteredLaunchLine = false
        @ObservationIgnored var ranPreviewScenario = false
        var previewAction: String?

        /// Enters the line that `-KnotEnterLine <text>` gives into the capture surface's model,
        /// as a person's keystrokes would reach it, and ends the capture, once per launch.
        func enterLaunchLine(arguments: [String] = ProcessInfo.processInfo.arguments) {
            guard !enteredLaunchLine, let index = arguments.firstIndex(of: Self.enterLineArgument),
                arguments.indices.contains(index + 1)
            else { return }
            enteredLaunchLine = true
            capture.fieldChanged(arguments[index + 1])
            done()
        }
    #endif

    /// Every model whose field can hold a typed capture now.
    private var visibleModels: [NoteViewModel] {
        [capture, panel.model] + (openNote.map { [$0] } ?? [])
    }

    /// The person left the surface, or the app: each field's typed capture ends, and its model
    /// saves what the field holds before it ends it (docs/product-spec.md §4.1). An empty field
    /// leaves nothing in the stream.
    func leave() {
        for model in visibleModels { model.endCapture() }
    }

    /// Ends every visible capture and reports whether the queued saves and ends succeeded.
    @discardableResult
    func flush() async -> Bool {
        let models = visibleModels
        for model in models { model.endCapture() }
        for model in models { await model.settle() }
        return models.allSatisfy { captureFinished($0) }
    }

    private func captureFinished(_ model: NoteViewModel) -> Bool { model.captureFinished }

    func prepareRestore() async -> Bool {
        await recording.stopAndSettle()
        return await flush()
    }

    /// What is wrong, by its code, so that a build with no usable place for its store says which
    /// error it met and the surface assumes no store (docs/product-spec.md §4.4).
    var problemCode: ErrorCode? {
        if let code = stream.problem?.code { return code }
        for model in visibleModels {
            if let code = model.problem?.code { return code }
        }
        return nil
    }
}

extension SurfaceProblem {
    /// The code of the error behind the problem, when one is.
    var code: ErrorCode? {
        switch self {
        case .couldNotSave(let code), .couldNotStartRecording(let code), .actionRefused(let code),
            .undoRefused(let code):
            code
        case .notAvailableYet:
            nil
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let shell = Shell()
    private var menuBar: MacMenuBar?
    var openSettings: OpenSettingsAction?
    #if DEBUG
        private var gateTermination: (any DispatchSourceSignal)?
    #endif
    static let quitLimit: Duration = .seconds(3)

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(shell.isTestLaunch ? .regular : .accessory)
        #if DEBUG
            if TwoProcessGate.isEnabled {
                // The scene's .presented launch behavior opens the window without a menu action.
                gateTermination = TwoProcessGate.listenForTermination(shell: shell)
                shell.start()
                return
            }
        #endif
        let menuBar = MacMenuBar(
            newNote: { [weak self] in
                self?.shell.panel.showTyping()
                self?.shell.panel.newNote()
            },
            open: { [weak self] in self?.showMainWindow() },
            settings: { [weak self] in self?.showSettings() },
            hotkeyHint: { [weak shell] in
                guard let shell, let shortcut = shell.recording.shortcut,
                    shell.settingsModel.settings.hotkey == shortcut
                else { return nil }
                return shell.settingsModel.hotkeyText
            })
        self.menuBar = menuBar
        shell.recording.shortcutDidChange = { [weak shell] in
            Task { await shell?.settingsModel.load() }
        }
        shell.recording.showRecordingIndicator = { [weak menuBar] live in menuBar?.setRecording(live) }
        shell.surfaces.attach { [weak self] in self?.navigate($0) }
        shell.panel.openSettings = { [weak self] in self?.showSettings() }
        shell.start()
        if shell.presentsMainWindowAtLaunch {
            Task { @MainActor in
                await Task.yield()
                MainWindowOpener.openIfNone()
            }
        }
        #if DEBUG
            if shell.debugOpensCommandLineSettings {
                Task { @MainActor in
                    await Task.yield()
                    openSettings?()
                }
            }
        #endif
    }

    func showMainWindow() {
        shell.mainWindowWillShow()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if let window = MainWindowOpener.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            MainWindowOpener.openIfNone()
        }
    }

    func mainWindowClosed() {
        shell.mainWindowClosed()
        NSApp.setActivationPolicy(.accessory)
    }

    func showSettings() {
        // The Dock icon belongs to the main window alone (docs/product-spec.md §6).
        NSApp.activate()
        openSettings?()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showMainWindow()
        return false
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let scheme = LiveConfiguration.currentFlavour() == .milestone ? "knot" : "knot-dev"
        for url in urls {
            if let destination = MacSurfaceRouter.destination(for: url, scheme: scheme) { navigate(destination) }
        }
    }

    private func navigate(_ destination: SurfaceDestination) {
        shell.start()
        switch destination {
        case .capture: shell.panel.showTyping()
        case .search:
            shell.searchRequested = true
            showMainWindow()
        case .note(let id):
            shell.open(id)
            showMainWindow()
        case .sketch: break
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await shell.checkStore() }
    }

    func applicationDidResignActive(_ notification: Notification) { shell.leave() }
    func applicationDidHide(_ notification: Notification) { shell.leave() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = QuitReply(sender)
        Task { @MainActor in
            await self.shell.recording.stopAndSettle()
            await self.shell.flush()
            reply.send()
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.quitLimit)
            reply.send()
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        shell.recording.shutDown()
    }
}

/// Opens the main window when it is not showing, through its item in the Window menu
/// (`OpenMainWindowButton`), which calls SwiftUI's `openWindow`. AppKit has no call that
/// presents a SwiftUI scene, and no view of the scene is alive to hold its `openWindow` action
/// while the window is closed.
@MainActor
enum MainWindowOpener {
    /// The main window's title, which is also its item in the Window menu.
    static let title = MainWindowTitle.resolve(
        infoDictionary: Bundle.main.infoDictionary, flavour: LiveConfiguration.currentFlavour())
    /// The scene's ID. It names the window's saved frame, which the system writes into the
    /// standard defaults domain, so it carries the `v1.` prefix (docs/architecture.md §7).
    static let sceneID = "v1.main"

    static var window: NSWindow? {
        NSApp.windows.first { ($0.isVisible || $0.isMiniaturized) && $0.title == title && !($0 is NSPanel) }
    }

    static func openIfNone() {
        guard window == nil else { return }
        for menu in [NSApp.windowsMenu].compactMap({ $0 }) + (NSApp.mainMenu?.items.compactMap(\.submenu) ?? []) {
            if let index = menu.items.firstIndex(where: { $0.title == title && $0.action != nil && $0.isEnabled }) {
                menu.performActionForItem(at: index)
                return
            }
        }
    }
}

/// The answer to a quit that waits, sent once: by the flush, or at the limit.
@MainActor
final class QuitReply {
    private let application: NSApplication
    private var sent = false

    init(_ application: NSApplication) {
        self.application = application
    }

    func send() {
        guard !sent else { return }
        sent = true
        application.reply(toApplicationShouldTerminate: true)
    }
}
