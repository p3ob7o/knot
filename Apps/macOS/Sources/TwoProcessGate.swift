#if DEBUG
    import AppKit
    import KnotApp
    import KnotCore

    /// The development-signed gate reads this app's visible window through AppKit. It needs
    /// no accessibility grant for another process and sends no events to the desktop.
    @MainActor
    enum TwoProcessGate {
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
            guard let fixture = ProcessInfo.processInfo.environment["KNOT_TWO_PROCESS_NOTE"], !fixture.isEmpty else {
                return
            }
            await shell.runLaunchSequence()
            guard (try? await shell.environment.notes.cursor()) != nil else { return }
            var ready = false
            while !Task.isCancelled {
                if let window = MainWindowOpener.window, window.isVisible, !window.isMiniaturized,
                    let content = window.contentView
                {
                    let found = contains(in: content, within: window.frame) {
                        $0.accessibilityLabel()?.contains(fixture) == true
                            || ($0.accessibilityValue() as? String)?.contains(fixture) == true
                    }
                    if ready, found {
                        mark("two-process: note visible")
                        return
                    }
                    if !ready {
                        guard !found else { return }
                        if contains(
                            in: content, within: window.frame,
                            matching: {
                                $0.accessibilityIdentifier() == "stream.empty.loaded"
                            })
                        {
                            mark("two-process: app ready")
                            ready = true
                        }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }

        private static func contains(
            in element: any NSAccessibilityProtocol, within frame: NSRect, depth: Int = 0,
            matching predicate: (any NSAccessibilityProtocol) -> Bool
        ) -> Bool {
            guard depth < 50 else { return false }
            if element.accessibilityFrame().intersects(frame), predicate(element) { return true }
            return (element.accessibilityChildren() ?? []).contains {
                guard let child = $0 as? any NSAccessibilityProtocol else { return false }
                return contains(in: child, within: frame, depth: depth + 1, matching: predicate)
            }
        }

        private static func mark(_ line: String) {
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }

        static func listenForTermination() -> any DispatchSourceSignal {
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { NSApp.terminate(nil) }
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
