#if os(iOS) || os(macOS)
    import AppIntents

    public struct KnotAppShortcuts: AppShortcutsProvider {
        @AppShortcutsBuilder public static var appShortcuts: [AppShortcut] {
            AppShortcut(
                intent: StartRecordingIntent(), phrases: ["Start recording in \(.applicationName)"],
                shortTitle: "Start Recording", systemImageName: "mic")
            AppShortcut(
                intent: StopRecordingIntent(), phrases: ["Stop recording in \(.applicationName)"],
                shortTitle: "Stop Recording", systemImageName: "stop.circle")
            AppShortcut(
                intent: OpenCaptureIntent(), phrases: ["Open capture in \(.applicationName)"],
                shortTitle: "Open Capture", systemImageName: "square.and.pencil")
            AppShortcut(
                intent: OpenSearchIntent(), phrases: ["Open search in \(.applicationName)"],
                shortTitle: "Open Search", systemImageName: "magnifyingglass")
        }
    }
#endif
