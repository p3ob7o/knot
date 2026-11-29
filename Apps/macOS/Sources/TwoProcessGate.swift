#if DEBUG
    import AppKit
    import KnotApp
    import KnotCore

    /// The development-signed gate reads this app's visible window through AppKit. It needs
    /// no accessibility grant for another process and sends no input to the desktop.
    @MainActor
    enum TwoProcessGate {
        private struct Observation {
            var hasWindow = false
            var cursorReady = false
            var ready = false
            var noteVisible = false
            var visitedCount = 0
            var reported = false
        }

        private static var observation = Observation()
        private static var isStopping = false

        static var isEnabled: Bool {
            let environment = ProcessInfo.processInfo.environment
            guard ProcessSigns.isAgent(environment), LiveConfiguration.currentFlavour() == .dev,
                let folder = Bundle.main.object(forInfoDictionaryKey: "KnotDevStoreFolder") as? String
            else { return false }
            let prefix = "two-process-"
            return folder.hasPrefix(prefix) && UUID(uuidString: String(folder.dropFirst(prefix.count))) != nil
                && environment["KNOT_TWO_PROCESS_GATE"] == folder
        }

        static var syncIsOff: Bool {
            let key = SettingKey.syncEnabled.rawValue
            guard let group = Bundle.main.object(forInfoDictionaryKey: "KnotAppGroup") as? String,
                let defaults = UserDefaults(suiteName: group), defaults.object(forKey: key) != nil
            else { return false }
            return !defaults.bool(forKey: key)
        }

        static func observeWindow(shell: Shell) async {
            defer { reportIncompleteObservation() }
            guard let fixture = ProcessInfo.processInfo.environment["KNOT_TWO_PROCESS_NOTE"], !fixture.isEmpty else {
                return
            }
            await shell.runLaunchSequence()
            guard (try? await shell.environment.notes.cursor()) != nil else { return }
            observation.cursorReady = true
            while !Task.isCancelled {
                let window = MainWindowOpener.window
                observation.hasWindow = window.map { $0.isVisible && !$0.isMiniaturized } ?? false
                observation.visitedCount = 0
                if let window, observation.hasWindow {
                    let scan = GateWindowAccessibility.scan(
                        window, for: observation.ready ? .text(fixture) : .identifier("stream.empty.loaded"))
                    observation.visitedCount = scan.visitedCount
                    if scan.found {
                        if observation.ready {
                            observation.noteVisible = true
                            mark("two-process: note visible")
                            return
                        }
                        observation.ready = true
                        mark("two-process: app ready")
                    }
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }

        private static func reportIncompleteObservation() {
            guard !observation.noteVisible, !observation.reported else { return }
            observation.reported = true
            let line =
                "two-process: window observation incomplete "
                + "hasWindow=\(observation.hasWindow) cursorReady=\(observation.cursorReady) "
                + "ready=\(observation.ready) visitedCount=\(observation.visitedCount)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }

        private static func mark(_ line: String) {
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }

        static func listenForTermination(shell: Shell) -> any DispatchSourceSignal {
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler {
                Task { @MainActor in
                    guard !isStopping else { return }
                    isStopping = true
                    reportIncompleteObservation()
                    await shell.recording.stopAndSettle()
                    let flushed = await shell.flush()
                    shell.recording.shutDown()
                    exit(flushed ? 0 : 1)
                }
            }
            source.resume()
            return source
        }

        // Run before SwiftUI starts, with the same sandbox and worktree identifier. This
        // also works after the first process was stopped before it could clean up itself.
        static func cleanUp() -> Bool {
            let configuration = LiveConfiguration.current()
            guard case .present(let container?) = configuration.appGroup,
                let folder = configuration.devStoreFolder
            else { return false }
            let live = LiveComposition(configuration: configuration)
            let directory = container.appending(path: folder, directoryHint: .isDirectory)
            guard live.locations?.storeRoot.deletingLastPathComponent() == directory else { return false }
            let defaults = UserDefaults(suiteName: live.launchStateSuite)
            defaults?.removePersistentDomain(forName: live.launchStateSuite)
            let preferencesRemoved = defaults?.synchronize() == true
            do {
                try FileManager.default.removeItem(at: directory)
                return preferencesRemoved
            } catch {
                return false
            }
        }
    }
#endif
