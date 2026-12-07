#if os(iOS)
    import SwiftUI

    /// Notes keeps the native search field next to New note and Record.
    public struct PhoneNotesToolbar: ToolbarContent {
        @Environment(\.knotTheme) private var theme
        let openSettings: () -> Void
        let showRecentlyDeleted: () -> Void
        let showCapture: () -> Void
        let recording: RecordingPhase
        let outcome: RecordingOutcome?
        let elapsed: () -> Duration?
        let toggleRecording: () -> Void

        /// - Parameter elapsed: read again each second while a recording runs.
        public init(
            openSettings: @escaping () -> Void, showRecentlyDeleted: @escaping () -> Void,
            showCapture: @escaping () -> Void, recording: RecordingPhase = .idle,
            outcome: RecordingOutcome? = nil, elapsed: @escaping () -> Duration? = { nil },
            toggleRecording: @escaping () -> Void
        ) {
            self.openSettings = openSettings
            self.showRecentlyDeleted = showRecentlyDeleted
            self.showCapture = showCapture
            self.recording = recording
            self.outcome = outcome
            self.elapsed = elapsed
            self.toggleRecording = toggleRecording
        }

        public var body: some ToolbarContent {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(action: openSettings) { Text("Settings", bundle: .module) }
                    Button(SettingsRow.recentlyDeleted.title, action: showRecentlyDeleted)
                } label: {
                    moreLabel
                }
                .accessibilityShowsLargeContentViewer { moreLabel }
            }
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.fixed, placement: .bottomBar)
            ToolbarItemGroup(placement: .bottomBar) {
                // The plain style keeps both controls at the hit target. The system's bar button
                // style makes them smaller.
                Button(action: showCapture) {
                    newNoteLabel
                        .labelStyle(.iconOnly)
                        .font(theme.type[.rowTitle])
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .frame(width: theme.sizes.hitTarget, height: theme.sizes.hitTarget)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityShowsLargeContentViewer { newNoteLabel }
                .accessibilityIdentifier("shell.compose")
                if recording.isRecording {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in recordButton(elapsed: elapsed()) }
                } else {
                    recordButton(elapsed: nil)
                }
            }
        }

        private func recordButton(elapsed: Duration?) -> some View {
            RecordButton(phase: recording, elapsed: elapsed, outcome: outcome, toolbar: true, action: toggleRecording)
                .buttonStyle(.plain)
                .accessibilityIdentifier("shell.record")
        }

        private var moreLabel: some View {
            Label {
                Text("More", bundle: .module)
            } icon: {
                Image(systemName: "ellipsis")
            }
        }

        private var newNoteLabel: some View {
            Label {
                Text("New note", bundle: .module)
            } icon: {
                Image(systemName: "square.and.pencil")
            }
        }
    }

    /// The leading button that dismisses the capture sheet back to Notes.
    public struct CaptureSheetToolbar: ToolbarContent {
        let showNotes: () -> Void

        public init(showNotes: @escaping () -> Void) {
            self.showNotes = showNotes
        }

        public var body: some ToolbarContent {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: showNotes) { notesLabel }
                    .accessibilityShowsLargeContentViewer { notesLabel }
                    .accessibilityIdentifier("shell.notes")
            }
        }

        private var notesLabel: some View {
            Label {
                Text("Notes", bundle: .module)
            } icon: {
                Image(systemName: "list.bullet")
            }
        }
    }
    /// The pushed note uses the same menu label and toolbar placement in the app and previews.
    public struct PhoneNoteToolbar<Items: View>: ToolbarContent {
        let items: Items

        public init(@ViewBuilder items: () -> Items) {
            self.items = items()
        }

        public var body: some ToolbarContent {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    items
                } label: {
                    label
                }
                .accessibilityShowsLargeContentViewer { label }
            }
        }

        private var label: some View {
            Label {
                Text("Note actions", bundle: .module)
            } icon: {
                Image(systemName: "ellipsis")
            }
        }
    }
#endif
