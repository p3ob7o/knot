#if !os(watchOS)
    import KnotCore
    import SwiftUI
    #if DEBUG && os(macOS)
        import AppKit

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

        public init(
            stream: StreamViewModel, search: SearchViewModel, showsInlineSearch: Bool = true,
            isRestoring: Bool = false, openSetupRow: ((SetupRow) -> Void)? = nil,
            open: @escaping (NoteID) -> Void
        ) {
            self.stream = stream
            self.search = search
            self.showsInlineSearch = showsInlineSearch
            self.isRestoring = isRestoring
            self.openSetupRow = openSetupRow
            self.open = open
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
                    #if os(iOS)
                        ForEach(stream.rows) { row in
                            rowButton(row)
                                .task(id: row.id == stream.rows.last?.id && stream.hasMore) {
                                    if row.id == stream.rows.last?.id, stream.hasMore {
                                        await stream.loadMore()
                                    }
                                }
                        }
                    #else
                        ForEach(stream.rows) { row in rowButton(row) }
                        if stream.hasMore {
                            ProgressView()
                                .task { await stream.loadMore() }
                        }
                    #endif
                }
            }
            #if os(iOS)
                .listStyle(.plain)
            #endif
            .animation(theme.motion.animation(for: .listChange, reduceMotion: reduceMotion), value: stream.rows)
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
                open(row.id)
            } label: {
                StreamRowView(row)
            }
            .buttonStyle(.plain)
            #if DEBUG && os(macOS)
                .background {
                    if gateStreamAccessibilityEnabled {
                        GateStreamMarker(title: row.title)
                    }
                }
            #endif
        }
    }
#endif
