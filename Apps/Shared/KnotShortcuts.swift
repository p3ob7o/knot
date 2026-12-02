#if !os(watchOS)
    import AppIntents
    import KnotIntents

    /// Shortcuts available in the iPhone, iPad and Mac apps (docs/architecture.md §14).
    struct KnotShortcuts: AppShortcutsProvider {
        static var appShortcuts: [AppShortcut] {
            AppShortcut(
                intent: CreateNoteIntent(),
                phrases: [
                    "New note in \(.applicationName)",
                    "Make a note in \(.applicationName)",
                    "Create a \(.applicationName) note",
                ],
                shortTitle: "New Note",
                systemImageName: "square.and.pencil")
            AppShortcut(
                intent: AppendTextIntent(),
                phrases: [
                    "Append to a note in \(.applicationName)",
                    "Add to a note in \(.applicationName)",
                ],
                shortTitle: "Append to Note",
                systemImageName: "text.append")
            AppShortcut(
                intent: FindNotesIntent(),
                phrases: [
                    "Search notes in \(.applicationName)",
                    "Find notes in \(.applicationName)",
                ],
                shortTitle: "Search Notes",
                systemImageName: "magnifyingglass")
            AppShortcut(
                intent: StartRecordingIntent(),
                phrases: [
                    "Start recording in \(.applicationName)",
                    "Record a note in \(.applicationName)",
                ],
                shortTitle: "Start Recording",
                systemImageName: "mic")
            AppShortcut(
                intent: StopRecordingIntent(),
                phrases: ["Stop recording in \(.applicationName)"],
                shortTitle: "Stop Recording",
                systemImageName: "stop.circle")
            AppShortcut(
                intent: OpenCaptureIntent(),
                phrases: ["Open capture in \(.applicationName)"],
                shortTitle: "Open Capture",
                systemImageName: "square.and.pencil")
            AppShortcut(
                intent: OpenSearchIntent(),
                phrases: ["Open search in \(.applicationName)"],
                shortTitle: "Open Search",
                systemImageName: "magnifyingglass")
        }
    }
#endif
