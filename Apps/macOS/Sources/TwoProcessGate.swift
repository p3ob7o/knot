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
                    if observation.ready {
                        if contains(
                            in: window,
                            matching: {
                                $0.accessibilityLabel()?.contains(fixture) == true
                                    || $0.accessibilityTitle()?.contains(fixture) == true
                                    || ($0.accessibilityValue() as? String)?.contains(fixture) == true
                            })
                        {
                            observation.noteVisible = true
                            mark("two-process: note visible")
                            return
                        }
                    } else if contains(
                        in: window,
                        matching: {
                            $0.accessibilityIdentifier() == "stream.empty.loaded"
                        })
                    {
                        observation.ready = true
                        mark("two-process: app ready")
                    }
                }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }

        private static func contains(
            in window: NSWindow, matching predicate: (any NSAccessibilityProtocol) -> Bool
        ) -> Bool {
            // Keep discovered elements alive for this scan so AppKit cannot reuse their identities.
            var elements: [any NSAccessibilityProtocol] = [window]
            var visited: Set<ObjectIdentifier> = [ObjectIdentifier(window)]
            func append(_ children: [Any]) {
                for case let child as any NSAccessibilityProtocol in children {
                    if visited.insert(ObjectIdentifier(child as AnyObject)).inserted { elements.append(child) }
                }
            }
            if let content = window.contentView { append([content]) }
            var index = 0
            while index < elements.count {
                let element = elements[index]
                index += 1
                observation.visitedCount = index
                if predicate(element), isVisible(element, in: window) { return true }
                // AppKit can put private cell proxies in its typed accessibility arrays.
                append(element.accessibilityChildren() ?? [])
                if let view = element as? NSView { append(view.subviews) }
                if let table = element as? NSTableView {
                    for row in 0..<table.numberOfRows {
                        if let view = table.rowView(atRow: row, makeIfNecessary: false) { append([view]) }
                    }
                }
            }
            return false
        }

        private static func isVisible(_ element: any NSAccessibilityProtocol, in window: NSWindow) -> Bool {
            var frame = element.accessibilityFrame()
            if let view = element as? NSView {
                guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
                if frame.isEmpty {
                    frame = window.convertToScreen(view.convert(view.bounds, to: nil))
                }
            }
            let overlap = frame.intersection(window.frame)
            return !overlap.isNull && overlap.width > 0 && overlap.height > 0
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

        static func listenForTermination() -> any DispatchSourceSignal {
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    reportIncompleteObservation()
                    NSApp.terminate(nil)
                    wakeApplication(NSApp)
                }
            }
            source.resume()
            return source
        }

        static func wakeApplication(_ application: NSApplication) {
            // Post a private AppKit event so an idle run loop can finish termination.
            if let event = NSEvent.otherEvent(
                with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)
            {
                application.postEvent(event, atStart: true)
            }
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
