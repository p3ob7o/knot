#if !os(watchOS)
    import CoreTransferable
    import KnotCore
    #if os(iOS)
        import UIKit
    #elseif os(macOS)
        import AppKit
    #endif
    import SwiftUI
    import UniformTypeIdentifiers
    #if DEBUG && os(macOS)
        extension EnvironmentValues {
            @Entry fileprivate var gateStreamAccessibilityEnabled = false
        }

        extension View {
            public func gateStreamAccessibility(enabled: Bool) -> some View {
                environment(\.gateStreamAccessibilityEnabled, enabled)
            }
        }

        /// The in-process gate can read this native view even when SwiftUI's list exposes
        /// only a reparented accessibility proxy. Keep it out of the user-facing AX tree.
        private struct GateStreamMarker: NSViewRepresentable {
            var identifier: String? = nil
            var title: String? = nil

            func makeNSView(context: Context) -> NSView {
                let view = NSView()
                view.setAccessibilityElement(false)
                return view
            }

            func updateNSView(_ view: NSView, context: Context) {
                view.setAccessibilityIdentifier(identifier)
                view.setAccessibilityTitle(title)
            }
        }
    #endif

    /// The stream, with search above it. A thin view: the behaviour is in `StreamViewModel` and
    /// `SearchViewModel`. The Watch shows no stream (docs/product-spec.md §6).
    public struct StreamView: View {
        @Environment(\.knotTheme) private var theme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        #if DEBUG && os(macOS)
            @State private var initialLoadFinished = false
            @Environment(\.gateStreamAccessibilityEnabled) private var gateStreamAccessibilityEnabled
        #endif
        let stream: StreamViewModel
        let search: SearchViewModel
        let showsInlineSearch: Bool
        let isRestoring: Bool
        let openSetupRow: ((SetupRow) -> Void)?
        let open: (NoteID) -> Void
        let copyNote: ((NoteID) -> Void)?
        let deleteNote: ((NoteID) -> Void)?
        @State private var deletion: NoteViewModel?

        public init(
            stream: StreamViewModel, search: SearchViewModel, showsInlineSearch: Bool = true,
            isRestoring: Bool = false, openSetupRow: ((SetupRow) -> Void)? = nil,
            copyNote: ((NoteID) -> Void)? = nil, deleteNote: ((NoteID) -> Void)? = nil,
            open: @escaping (NoteID) -> Void
        ) {
            self.stream = stream
            self.search = search
            self.showsInlineSearch = showsInlineSearch
            self.isRestoring = isRestoring
            self.openSetupRow = openSetupRow
            self.open = open
            self.copyNote = copyNote
            self.deleteNote = deleteNote
        }

        public var body: some View {
            List {
                Section {
                    if showsInlineSearch {
                        SearchField(text: search.query, onChange: search.setQuery)
                    }
                    if let problem = search.displayedProblem(streamProblem: stream.problem) {
                        Banner(problem.message, symbol: "exclamationmark.icloud", role: .failed)
                            .listRowSeparator(.hidden)
                    }
                    if let arrival = stream.arrival {
                        Banner(
                            arrival.message, symbol: "tray.and.arrow.down", dismiss: stream.dismissArrivalNotice
                        ) {
                            Button {
                                if let first = arrival.notes.first { open(first) }
                                stream.dismissArrivalNotice()
                            } label: {
                                Text("Show", bundle: .module)
                                    #if os(iOS)
                                        .foregroundStyle(theme.colors[.textPrimary])
                                    #endif
                            }
                            .modifier(NoticeActionStyle())

                        }
                        .listRowSeparator(.hidden)
                    }
                }
                if let results = search.results {
                    if let query = search.emptyResultsQuery, !showsInlineSearch {
                        ContentUnavailableView {
                            Label {
                                Text("No Results for “\(query)”", bundle: .module)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "magnifyingglass")
                            }
                        }
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(results) { row in rowButton(row) }
                    }
                } else if isRestoring, stream.rows.isEmpty {
                    ProgressView {
                        Text("Syncing notes…", bundle: .module)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .listRowSeparator(.hidden)
                } else if let firstRun = stream.firstRun {
                    emptyState(firstRun)
                } else {
                    ForEach(stream.rows) { row in
                        rowButton(row)
                            .task(id: row.id == stream.rows.last?.id && stream.hasMore) {
                                if row.id == stream.rows.last?.id, stream.hasMore {
                                    await stream.loadMore()
                                }
                            }
                    }
                }
            }
            #if os(iOS)
                .listStyle(.plain)
            #endif
            .animation(theme.motion.animation(for: .listChange, reduceMotion: reduceMotion), value: stream.rows)
            .safeAreaInset(edge: .bottom) {
                if let deletion, let offer = deletion.undoOffer {
                    UndoCapsule(offer) {
                        deletion.undo()
                        Task {
                            await deletion.settle()
                            if !search.query.isEmpty { search.setQuery(search.query) }
                        }
                    }
                } else if let problem = deletion?.problem {
                    Banner(problem.message, symbol: "exclamationmark.triangle.fill", role: .failed)
                        .padding(.horizontal)
                }
            }
            .animation(theme.motion.animation(for: .banner, reduceMotion: reduceMotion), value: deletion?.undoOffer)
            .task {
                await stream.load()
                #if DEBUG && os(macOS)
                    initialLoadFinished = !Task.isCancelled
                #endif
            }
            .task { await stream.observeChanges() }
        }

        private func emptyState(_ content: FirstRunContent) -> some View {
            #if DEBUG && os(macOS)
                var view = FirstRunView(content, onOpen: openSetupRow, onDismiss: stream.dismissSetupRow)
                view.initialLoadFinished = initialLoadFinished
                return view.background {
                    if gateStreamAccessibilityEnabled && initialLoadFinished {
                        GateStreamMarker(identifier: "stream.empty.loaded")
                    }
                }
            #else
                FirstRunView(content, onOpen: openSetupRow, onDismiss: stream.dismissSetupRow)
            #endif
        }

        private func rowButton(_ row: StreamRowModel) -> some View {
            Button {
                deletion?.dismissUndo()
                open(row.id)
            } label: {
                StreamRowView(row)
            }
            .buttonStyle(.plain)
            .contextMenu {
                copyAction(row.id)
                ShareLink(
                    item: StreamNoteShare(id: row.id, stream: stream),
                    preview: SharePreview(Text(row.title))
                ) {
                    Label {
                        Text("Share note…", bundle: .module)
                    } icon: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                Section { deleteAction(row.id) }
            }
            #if os(iOS)
                .swipeActions(edge: .trailing) { deleteAction(row.id, title: "Delete") }
                .swipeActions(edge: .leading) { copyAction(row.id, title: "Copy") }
            #endif
            #if DEBUG && os(macOS)
                .background {
                    if gateStreamAccessibilityEnabled {
                        GateStreamMarker(title: row.title)
                    }
                }
            #endif
        }
        private func copyAction(_ id: NoteID, title: LocalizedStringKey = "Copy note") -> some View {
            Button {
                if let copyNote {
                    copyNote(id)
                } else {
                    Task {
                        guard let text = try? await stream.shareableText(of: id) else { return }
                        #if os(iOS)
                            UIPasteboard.general.string = text
                        #elseif os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        #endif
                    }
                }
            } label: {
                Label {
                    Text(title, bundle: .module)
                } icon: {
                    Image(systemName: "doc.on.doc")
                }
            }
        }

        private func deleteAction(_ id: NoteID, title: LocalizedStringKey = "Delete note") -> some View {
            Button(role: .destructive) {
                if let deleteNote {
                    deleteNote(id)
                } else {
                    Task {
                        deletion = await stream.deleteNote(id)
                        if !search.query.isEmpty { search.setQuery(search.query) }
                    }
                }
            } label: {
                Label {
                    Text(title, bundle: .module)
                } icon: {
                    Image(systemName: "trash")
                }
            }
        }
    }

    private struct StreamNoteShare: Transferable {
        let id: NoteID
        let stream: StreamViewModel

        static var transferRepresentation: some TransferRepresentation {
            DataRepresentation(exportedContentType: .utf8PlainText) { item in
                try await Data(item.stream.shareableText(of: item.id).utf8)
            }
        }
    }
#endif
