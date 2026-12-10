import AppKit
import KnotCore
import KnotExport
import KnotUI
import SwiftUI
import UniformTypeIdentifiers

struct MainWindow: View {
    let shell: Shell
    @Environment(\.knotTheme) private var theme
    @Environment(\.timeZone) private var timeZone
    @FocusState private var searchFocused: Bool
    @State private var sharedFile: ShareFile?
    @State private var shareFailed = false

    var body: some View {
        @Bindable var shell = shell
        NavigationSplitView {
            StreamView(
                stream: shell.stream, search: shell.search, showsInlineSearch: false,
                isRestoring: shell.isRestoringStream, deleteNote: shell.deleteNote, open: shell.open
            )
            #if DEBUG
                .gateStreamAccessibility(enabled: TwoProcessGate.isEnabled)
            #endif
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 220, ideal: 280)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: theme.spacing.space2) {
                    if let offer = shell.sidebarDeletion.model?.undoOffer {
                        UndoCapsule(offer, undo: shell.undoSidebarDeletion)
                    }
                    if let problem = shell.sidebarDeletion.model?.problem {
                        Banner(problem.message, symbol: "exclamationmark.triangle.fill", role: .failed)
                    }
                    if let code = shell.problemCode { ProblemCode(code: code) }
                }
            }
        } detail: {
            VStack(spacing: 0) {
                if case .paused(let pause) = shell.syncIndicator.status {
                    SyncPresentation(question: pause) { answer in
                        Task { await shell.environment.sync.answer(pause, answer) }
                    }
                }
                NoteView(
                    model: shell.detailModel, player: shell.player,
                    openMicrophoneSettings: MacMicrophone.openPrivacySettings, shareSegment: shareSegment,
                    observesRecordings: false
                )
                .disabled(shell.isDeletingDetail)
                .background {
                    let detail = shell.detail
                    MacCaptureFocusRequest(
                        fieldReady: shell.detailModel.fieldAcceptsTyping,
                        allowed: !shell.searchPresented && !shell.searchRequested && !shell.isDeletingDetail,
                        request: shell.captureFocusRequest
                    ) {
                        shell.captureFocusReady(for: detail)
                    }
                }
                .onChange(of: shell.detailModel.isNewNote) { wasNew, isNew in
                    // New note from NoteView's own button or ⌘N shortcut dismisses Search and
                    // moves focus to the capture field, matching Shell.newNote(). Because this
                    // sits inside .id(shell.detail), switching detail to a fresh capture surface
                    // does not trigger it.
                    if !wasNew, isNew { shell.dismissSearchAndFocusCapture() }
                }
                .id(shell.detail)
                .frame(maxWidth: theme.sizes.readableWidth)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #if DEBUG
                    if let action = shell.previewAction {
                        Text(action).accessibilityLabel(Text(verbatim: action)).accessibilityIdentifier("test.action")
                    }
                    if shell.debugDropTarget { DebugNoteDropTarget() }
                    if shell.debugFocusProbe { DebugCaptureFocus() }
                #endif
            }
            .background(theme.colors[.background])
        }
        .environment(\.knotTheme, theme.macWindow)
        .transaction { transaction in
            if shell.isTestLaunch {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .searchable(
            text: Binding(get: { shell.search.query }, set: shell.search.setQuery),
            isPresented: $shell.searchPresented, placement: .toolbar, prompt: "Search"
        )
        .searchFocused($searchFocused)
        .onChange(of: shell.searchRequested, initial: true) { _, requested in
            if requested {
                shell.searchPresented = true
                searchFocused = true
                shell.searchRequested = false
            }
        }
        .onChange(of: shell.searchPresented) { _, presented in
            if !presented { searchFocused = false }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    shell.panel.showTyping()
                } label: {
                    Label("Capture", systemImage: "text.cursor")
                }
                .help("Type a new thought")
                .accessibilityIdentifier("shell.capture")
            }
            if let record = shell.detailModel.record, record.isShown {
                ToolbarItemGroup(placement: .primaryAction) {
                    ShareLink(item: NoteMarkdown.plainText(record)) {
                        Label("Share note", systemImage: "square.and.arrow.up")
                    }
                    noteActions(for: record)
                    NoteDragHandle(record: record, timeZone: timeZone)
                        .frame(width: 28, height: 28)
                }
            } else {
                ToolbarItem {
                    Button("Recently deleted", systemImage: "trash") { shell.showsRecentlyDeleted = true }
                }
            }
        }
        .sheet(isPresented: $shell.showsRecentlyDeleted) {
            MacRecentlyDeleted(model: shell.recentlyDeleted)
        }
        .task(id: shell.sidebarDeletion.model?.undoOffer) {
            await shell.observeSidebarDeletionUndo()
        }
        .onChange(of: shell.detailModel.fieldText) { _, text in
            if !text.isEmpty {
                shell.sidebarDeletion.dismissForDetailActivity(
                    fieldText: text, typedCapture: shell.detailModel.typedCapture,
                    recording: shell.detailModel.recording)
            }
        }
        .onChange(of: shell.detailModel.typedCapture) { _, capture in
            if capture != nil {
                shell.sidebarDeletion.dismissForDetailActivity(
                    fieldText: shell.detailModel.fieldText, typedCapture: capture,
                    recording: shell.detailModel.recording)
            }
        }
        .onChange(of: shell.detailModel.recording) { _, phase in
            if phase != .idle {
                shell.sidebarDeletion.dismissForDetailActivity(
                    fieldText: shell.detailModel.fieldText, typedCapture: shell.detailModel.typedCapture,
                    recording: phase)
            }
        }
        .sheet(item: $sharedFile) { file in
            VStack(spacing: 16) {
                ShareLink(item: file.url) { Label("Share file", systemImage: "square.and.arrow.up") }
                Button("Close") { sharedFile = nil }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
        }
        .alert("Knot couldn’t share the file.", isPresented: $shareFailed) {}
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willMiniaturizeNotification)) { notice in
            if let window = notice.object as? NSWindow, window === MainWindowOpener.window { shell.leave() }
        }
        .task {
            await shell.runLaunchSequence()
            #if DEBUG
                shell.enterLaunchLine()
                await shell.runPreviewScenario()
            #endif
        }
        #if DEBUG
            .task {
                if TwoProcessGate.isEnabled { await TwoProcessGate.observeWindow(shell: shell) }
            }
        #endif
    }

    private func noteActions(for record: NoteRecord) -> some View {
        NoteActionsButton(
            record: record, timeZone: timeZone,
            openRecentlyDeleted: { shell.showsRecentlyDeleted = true },
            canDelete: { shell.detailModel.recording == .idle && !shell.detailModel.isEnding },
            deleteNote: { shell.deleteNote(record.note.id) })
    }

    private func shareSegment(_ id: SegmentID) {
        let note = shell.detailModel
        Task {
            await note.fetchAttachments()
            if let item = try? await note.shareFile(id, timeZone: timeZone), case .file(let url) = item.content {
                sharedFile = ShareFile(url: url)
            } else {
                shareFailed = true
            }
        }
    }

    private struct ShareFile: Identifiable {
        let url: URL
        var id: URL { url }
    }
}

/// A native toolbar button that opens an AppKit menu. SwiftUI's toolbar `Menu` produces a menu
/// button element that macOS 27's accessibility audit faults as missing an action.
private struct NoteActionsButton: View {
    let record: NoteRecord
    let timeZone: TimeZone
    let openRecentlyDeleted: () -> Void
    /// Whether the note can be deleted now: not while a recording runs or an end is in flight.
    let canDelete: () -> Bool
    let deleteNote: () -> Void
    @State private var presenter = NoteActionsMenuPresenter()

    var body: some View {
        Button("Note actions", systemImage: "ellipsis") {
            presenter.present(
                for: record, timeZone: timeZone,
                openRecentlyDeleted: openRecentlyDeleted,
                canDelete: canDelete(), deleteNote: deleteNote)
        }
        .help("Note actions")
    }
}

@MainActor
private final class NoteActionsMenuPresenter: NSObject, NSMenuItemValidation {
    private var activePicker: NSSharingServicePicker?
    private var copyAction: (() -> Void)?
    private var recentlyDeletedAction: (() -> Void)?
    private var deleteAction: (() -> Void)?
    private var allowsDelete = true

    func present(
        for record: NoteRecord, timeZone: TimeZone,
        openRecentlyDeleted: @escaping () -> Void, canDelete: Bool, deleteNote: @escaping () -> Void
    ) {
        guard let window = MainWindowOpener.window ?? NSApp.keyWindow,
            let content = window.contentView
        else { return }

        copyAction = {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(NoteMarkdown.plainText(record), forType: .string)
        }
        recentlyDeletedAction = openRecentlyDeleted
        deleteAction = deleteNote
        allowsDelete = canDelete

        let menu = NSMenu(title: String(localized: "Note actions"))
        let copyItem = NSMenuItem(
            title: String(localized: "Copy note"), action: #selector(performCopy(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(copyItem)

        let markdown = ShareItems.markdown(of: record, timeZone: timeZone)
        let data: Data
        if case .data(let bytes) = markdown.content {
            data = bytes
        } else {
            data = Data(NoteMarkdown.render(record).utf8)
        }
        let provider = NSItemProvider()
        provider.suggestedName = markdown.suggestedName ?? "Note.md"
        let contentType = UTType(ShareItem.markdownType) ?? .plainText
        provider.registerDataRepresentation(for: contentType, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        let picker = NSSharingServicePicker(items: [provider])
        activePicker = picker
        let shareItem = picker.standardShareMenuItem
        shareItem.title = String(localized: "Share note…")
        shareItem.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        menu.addItem(shareItem)

        let deletedItem = NSMenuItem(
            title: String(localized: "Recently deleted"), action: #selector(performRecentlyDeleted(_:)),
            keyEquivalent: "")
        deletedItem.target = self
        deletedItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        menu.addItem(deletedItem)

        menu.addItem(.separator())

        let deleteItem = NSMenuItem(
            title: String(localized: "Delete note"), action: #selector(performDelete(_:)), keyEquivalent: "")
        deleteItem.target = self
        deleteItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        menu.addItem(deleteItem)

        let host = content.superview ?? content
        let point: NSPoint
        if let event = NSApp.currentEvent, event.window === window,
            event.type == .leftMouseUp || event.type == .leftMouseDown
        {
            let inHost = host.convert(event.locationInWindow, from: nil)
            point = NSPoint(x: inHost.x, y: host.isFlipped ? inHost.y + 12 : inHost.y - 12)
        } else if let anchor = Self.actionButton(in: host) {
            let frame = host.convert(anchor.bounds, from: anchor)
            point = NSPoint(x: frame.minX, y: host.isFlipped ? frame.maxY + 4 : frame.minY - 4)
        } else {
            point = NSPoint(x: host.bounds.maxX - 48, y: host.isFlipped ? 48 : host.bounds.maxY - 48)
        }
        menu.popUp(positioning: nil, at: point, in: host)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(performDelete(_:)) { return allowsDelete }
        return true
    }

    @objc private func performCopy(_ sender: Any?) { copyAction?() }
    @objc private func performRecentlyDeleted(_ sender: Any?) { recentlyDeletedAction?() }
    @objc private func performDelete(_ sender: Any?) { deleteAction?() }

    private static func actionButton(in root: NSView) -> NSButton? {
        let title = String(localized: "Note actions")
        var pending: [NSView] = [root]
        while let next = pending.popLast() {
            if let button = next as? NSButton,
                button.accessibilityLabel() == title || button.accessibilityTitle() == title
            {
                return button
            }
            pending += next.subviews
        }
        return nil
    }
}

struct MacRecentlyDeleted: View {
    let model: RecentlyDeletedViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.knotTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recently deleted")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            RecentlyDeletedView(model: model)
                .environment(\.knotTheme, theme.macWindow)
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(theme.colors[.background])
                .accessibilityLabel("Recoverable items")
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(24)
        .frame(minWidth: 420, minHeight: 320)
        .background(theme.colors[.background])
        .background(RecentlyDeletedSheetAccessibility())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recently deleted")
        .accessibilityIdentifier("shell.recently-deleted")
    }
}

/// AppKit exposes the sheet's hosting group and outline separately from the SwiftUI content.
private struct RecentlyDeletedSheetAccessibility: NSViewRepresentable {
    func makeNSView(context: Context) -> HostLabelView { HostLabelView() }

    func updateNSView(_ view: HostLabelView, context: Context) {}

    final class HostLabelView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didUpdateNotification, object: nil)
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidUpdate), name: NSWindow.didUpdateNotification, object: window)
            DispatchQueue.main.async { [weak self] in self?.labelSheet() }
        }

        @objc private func windowDidUpdate(_ notification: Notification) {
            labelSheet()
        }

        private func labelSheet() {
            guard let window, window.sheetParent != nil, let content = window.contentView else { return }
            let title = String(localized: "Recently deleted")
            if content.accessibilityLabel() != title {
                content.setAccessibilityLabel(title)
            }
            for case let group as any NSAccessibilityProtocol in window.accessibilityChildren() ?? []
            where group.accessibilityRole() == .group && group.accessibilityFrame() == content.accessibilityFrame()
                && (group.accessibilityLabel() ?? "").isEmpty
            {
                group.setAccessibilityLabel(title)
            }
            labelOutline(in: content)
        }

        private func labelOutline(in view: NSView) {
            if let outline = view as? NSOutlineView {
                let label = String(localized: "Recoverable items")
                if (outline.accessibilityLabel() ?? "").isEmpty {
                    outline.setAccessibilityLabel(label)
                }
                return
            }
            for child in view.subviews { labelOutline(in: child) }
        }
    }
}

extension Theme {
    fileprivate var macWindow: Theme {
        var result = self
        // Keep full-strength ink for small text and a heavier weight for small notices in the Mac audit.
        result.colors = ColorPalette(
            Dictionary(
                uniqueKeysWithValues: ColorRole.allCases.map { role in
                    let color =
                        switch role {
                        case .textSecondary, .labelSecondary, .pending, .quietMark:
                            colors[.accent]
                        default: colors[role]
                        }
                    return (role, color)
                }))
        result.type = TypeRamp(
            Dictionary(
                uniqueKeysWithValues: TypeRole.allCases.map { role in
                    let font: Font =
                        switch role {
                        case .notice, .banner: .headline
                        case .appendCaption: .subheadline.weight(.medium)
                        default: type[role]
                        }
                    return (role, font)
                }))
        return result
    }
}

struct ProblemCode: View {
    let code: ErrorCode

    var body: some View {
        Text("Code: \(code.rawValue)")
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 6)
            .accessibilityIdentifier("shell.problem-code")
    }
}

#if DEBUG
    /// XCTest's hasFocus is unavailable on macOS. Read the window's initial AppKit responder.
    private struct DebugCaptureFocus: View {
        @State private var focused = false

        var body: some View {
            Text(focused ? "Capture field focused" : "Waiting for capture field focus")
                .accessibilityIdentifier("test.capture-focus")
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification)) { notice in
                    if let window = notice.object as? NSWindow, window === MainWindowOpener.window {
                        focused = MacCaptureFocusRequest.captureHasFocus(in: window)
                    }
                }
        }
    }

    private struct DebugNoteDropTarget: View {
        @State private var text = ""

        var body: some View {
            TextField("Drop text", text: $text)
                .accessibilityIdentifier("test.drop-text")
                .padding()
        }
    }
#endif
