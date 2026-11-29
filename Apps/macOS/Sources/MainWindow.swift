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
    @State private var searchPresented = false
    @State private var noteActionsPresented = false
    @State private var sharedFile: ShareFile?
    @State private var shareFailed = false
    @State private var syncStatus: SyncStatus = .off
    @State private var restoredStream = false

    var body: some View {
        @Bindable var shell = shell
        NavigationSplitView {
            StreamView(
                stream: shell.stream, search: shell.search, showsInlineSearch: false,
                isRestoring: syncStatus == .fetching && !restoredStream, open: shell.open
            )
            #if DEBUG
                .gateStreamAccessibility(enabled: TwoProcessGate.isEnabled)
            #endif
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(theme.colors[.background])
            .navigationSplitViewColumnWidth(min: 220, ideal: 280)
            .safeAreaInset(edge: .bottom) {
                if let code = shell.problemCode { ProblemCode(code: code) }
            }
        } detail: {
            VStack(spacing: 0) {
                if case .paused(let pause) = syncStatus {
                    syncQuestion(pause)
                }
                NoteView(model: shell.detailModel, player: shell.player, shareSegment: shareSegment)
                    .background {
                        if !searchPresented, !shell.searchRequested {
                            MacCaptureFocusRequest(model: shell.detailModel)
                        }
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
            isPresented: $searchPresented, placement: .toolbar, prompt: "Search"
        )
        .searchFocused($searchFocused)
        .onChange(of: shell.searchRequested, initial: true) { _, requested in
            if requested {
                searchPresented = true
                searchFocused = true
                shell.searchRequested = false
            }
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
                    Button("More", systemImage: "ellipsis.circle") {
                        noteActionsPresented.toggle()
                    }
                    .popover(isPresented: $noteActionsPresented) {
                        noteActions(for: record)
                    }
                    NoteDragHandle(record: record, timeZone: timeZone)
                        .frame(width: 28, height: 28)
                }
            } else {
                ToolbarItem {
                    Button("Recently deleted", systemImage: "trash") { shell.showsRecentlyDeleted = true }
                }
            }
        }
        .onChange(of: shell.detail) { noteActionsPresented = false }
        .sheet(isPresented: $shell.showsRecentlyDeleted) {
            MacRecentlyDeleted(model: shell.recentlyDeleted)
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
        .task {
            for await status in shell.environment.sync.statusUpdates() {
                syncStatus = status
                if !shell.stream.rows.isEmpty { restoredStream = true }
            }
        }
        #if DEBUG
            .task {
                if TwoProcessGate.isEnabled { await TwoProcessGate.observeWindow(shell: shell) }
            }
        #endif
    }

    private func noteActions(for record: NoteRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Copy note") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(NoteMarkdown.plainText(record), forType: .string)
                noteActionsPresented = false
            }
            ShareLink(
                item: MarkdownShare(record: record, timeZone: timeZone), preview: SharePreview("Note")
            ) {
                Text("Share Markdown…")
            }
            Button("Delete note", role: .destructive) {
                noteActionsPresented = false
                shell.detailModel.deleteNote()
            }
            Button("Recently deleted") {
                noteActionsPresented = false
                shell.showsRecentlyDeleted = true
            }
            Divider()
            Button("Close") { noteActionsPresented = false }
                .keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(width: 180)
        .padding(12)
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

    @ViewBuilder private func syncQuestion(_ reason: SyncQuestion) -> some View {
        switch reason {
        case .accountChanged:
            Banner("Your iCloud account changed.", symbol: "icloud") {
                Button("Sync with this account") { answer(reason, .upload) }
                Button("Keep notes on this Mac") { answer(reason, .keepPaused) }
            }
        case .zoneRemoved:
            Banner("Your notes were removed from iCloud.", symbol: "icloud.slash") {
                Button("Put notes back in iCloud") { answer(reason, .upload) }
                Button("Keep notes on this Mac") { answer(reason, .keepPaused) }
            }
        default:
            EmptyView()
        }
    }

    private func answer(_ reason: SyncQuestion, _ answer: SyncAnswer) {
        Task { await shell.environment.sync.answer(reason, answer) }
    }

    private struct ShareFile: Identifiable {
        let url: URL
        var id: URL { url }
    }
}

struct MacRecentlyDeleted: View {
    let model: RecentlyDeletedViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.knotTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private var listBackground: Color { colorScheme == .dark ? .black : .white }

    private var sheetTheme: Theme {
        var result = theme.macWindow
        let type = result.type
        result.type = TypeRamp(
            Dictionary(
                uniqueKeysWithValues: TypeRole.allCases.map { role in
                    (role, role == .metaLine ? .headline : type[role])
                }))
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recently deleted")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            RecentlyDeletedView(model: model)
                .environment(\.knotTheme, sheetTheme)
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(listBackground)
                .accessibilityLabel("Recoverable items")
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(24)
        .frame(minWidth: 420, minHeight: 320)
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
        // Keep small labels and notices readable in both columns and the Recently Deleted list.
        result.colors = ColorPalette(
            Dictionary(
                uniqueKeysWithValues: ColorRole.allCases.map { role in
                    let color =
                        switch role {
                        case .textPrimary, .textSecondary, .labelSecondary, .pending, .quietMark:
                            colors[.accent]
                        case .surface: colors[.background]
                        default: colors[role]
                        }
                    return (role, color)
                }))
        result.type = TypeRamp(
            Dictionary(
                uniqueKeysWithValues: TypeRole.allCases.map { role in
                    (role, role == .notice || role == .banner ? .headline : type[role])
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
