#if os(macOS)
    import AppKit
    import CoreFoundation
    import Darwin
    import Foundation
    import KnotAgent
    import KnotCore
    import KnotStore
    import Speech

    struct LiveTool {
        private let tool: ToolInfo
        private let environment: [String: String]
        private let group: String?
        private let worktree: String?
        private let appID: String
        private let flavour: StoreLocations.Flavour
        private let gates: MilestoneGates
        private let clock = SystemWallClock()
        private let ids = SystemIDGenerator()
        private let launchID: LaunchID

        init(info: [String: Any], tool: ToolInfo, environment: [String: String]) {
            func value(_ key: String) -> String? {
                guard let text = info[key] as? String, !text.isEmpty, !text.hasPrefix("$(") else { return nil }
                return text
            }
            launchID = ids.make()
            self.tool = tool
            self.environment = environment
            group = value("KnotSyncAvailable") == "YES" ? value("KnotAppGroup") : nil
            worktree = value("KnotDevStoreFolder")
            flavour = tool.flavour == "milestone" ? .milestone : .dev
            if let bundleID = value("CFBundleIdentifier"), bundleID.hasSuffix(".cli") {
                appID = String(bundleID.dropLast(".cli".count))
            } else {
                appID = flavour == .milestone ? "com.p3ob7o.knot" : "com.p3ob7o.knot.dev"
            }
            let level = value("KnotMilestoneLevel").flatMap(MilestoneLevel.init(infoValue:))
            gates = MilestoneGates(level: flavour == .milestone ? level ?? .m1 : nil)
        }

        /// The signed tool shares the app-group defaults domain with the Mac app.
        func settingsSelection() throws(KnotError) -> (root: URL?, suite: String) {
            if let root = environment["KNOT_CLI_STORE_ROOT"], flavour == .dev {
                let url = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
                guard !root.isEmpty, Self.isTemporary(url) else { throw KnotError.devStoreFolderInvalid }
                return (url, url.appending(path: "cli-settings", directoryHint: .notDirectory).path)
            }
            guard let group else { throw KnotError.groupContainerMissing }
            return (nil, group)
        }

        func open(
            output: any TextOutput, refreshAccess: Bool = false,
            groupContainer: (String) -> URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:)
        ) throws(KnotError) -> AgentContext {
            guard gates.isOpen(.commandLine) else { throw KnotError.accessOff }
            let (override, suite) = try settingsSelection()
            #if DEBUG
                if environment["KNOT_TWO_PROCESS_GATE"] != nil {
                    guard usesTwoProcessGateConsent, override == nil, !refreshAccess else {
                        throw KnotError.devStoreFolderInvalid
                    }
                }
            #endif

            // The opt-in is device-local. Check it before even resolving the store's folder.
            let consent = CommandLineConsent(suite: suite)
            #if DEBUG
                let gateAccess: (@Sendable () -> Bool)? =
                    if override == nil, !refreshAccess, usesTwoProcessGateConsent { { true } } else { nil }
            #else
                let gateAccess: (@Sendable () -> Bool)? = nil
            #endif
            let hasAccess =
                gateAccess?()
                ?? (refreshAccess
                    ? consent.isOn()
                    : UserDefaults(suiteName: suite)?.bool(forKey: SettingKey.commandLineAccess.rawValue) == true)
            guard hasAccess else { throw KnotError.accessOff }
            let locations: StoreLocations
            if let override {
                locations = .testing(root: override)
                // The temporary override must also keep the database itself in the temporary root.
                guard
                    locations.database.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                        .starts(with: override.pathComponents)
                else { throw KnotError.devStoreFolderInvalid }
            } else {
                locations = try StoreLocations.resolve(
                    flavour: flavour, platform: .macOS, appContainer: .applicationSupportDirectory,
                    appGroup: .present(container: groupContainer(suite)),
                    devStoreFolder: worktree, environment: environment)
            }

            let store = try OpenedStore.open(
                locations: locations, role: .tool, settingsSuite: suite, clock: clock, ids: ids,
                toolAccessCheck: gateAccess)
            let settings: any SettingsStore
            if let accessCheck = gateAccess {
                settings = ConsentSettings(store: store.settings, accessCheck: accessCheck)
            } else if refreshAccess {
                settings = ConsentSettings(store: store.settings, accessCheck: consent.isOn)
            } else {
                settings = store.settings
            }
            return AgentContext(
                tool: tool, notes: store.notes, settings: settings, gates: gates,
                clock: clock, ids: ids, notifier: store.notifier, launchID: launchID,
                app: MacAppPresence(bundleID: appID),
                speech: LocalSpeechReadiness(settings: store.settings),
                assets: ExportAssets(store: store.assets, notes: store.notes, locations: locations),
                store: locations.database.path, input: StandardInput(), output: output)
        }

        // The isolated gate build grants consent only in this process, including for the
        // transaction's recheck. Persisted values in the group suite take precedence over
        // the argument domain, and writing the setting there would affect other builds.
        private var usesTwoProcessGateConsent: Bool {
            #if DEBUG
                let prefix = "two-process-"
                guard flavour == .dev, ProcessSigns.isAgent(environment),
                    let worktree, worktree.hasPrefix(prefix), environment["KNOT_TWO_PROCESS_GATE"] == worktree
                else { return false }
                return UUID(uuidString: String(worktree.dropFirst(prefix.count))) != nil
            #else
                return false
            #endif
        }

        private static func isTemporary(_ url: URL) -> Bool {
            // TMPDIR can be overridden by the caller. Use the system roots so that a
            // development binary cannot be pointed at the milestone app's store.
            var roots = [URL(fileURLWithPath: "/tmp", isDirectory: true)]
            let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
            if length > 1 {
                var path = [UInt8](repeating: 0, count: length)
                let written = path.withUnsafeMutableBytes { bytes in
                    confstr(
                        _CS_DARWIN_USER_TEMP_DIR, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), bytes.count)
                }
                if written == length {
                    roots.append(
                        URL(fileURLWithPath: String(decoding: path.dropLast(), as: UTF8.self), isDirectory: true))
                }
            }
            return roots.contains { root in
                let parts = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                return url.pathComponents.count > parts.count && url.pathComponents.starts(with: parts)
            }
        }
    }

    /// Read the exact defaults domain so another process's edits are visible immediately.
    /// UserDefaults' suite search list can retain a stale value even after synchronize().
    private struct CommandLineConsent {
        let suite: String

        func isOn() -> Bool {
            let domain = suite as CFString
            guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
                return false
            }
            let key = SettingKey.commandLineAccess.rawValue as CFString
            let enabled = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            guard let enabled, CFGetTypeID(enabled) == CFBooleanGetTypeID() else { return false }
            return (enabled as? Bool) == true
        }
    }

    private struct ConsentSettings: SettingsStore {
        let store: StoreSettings
        let accessCheck: @Sendable () -> Bool

        func load() async throws(KnotError) -> Settings {
            var settings = try await store.load()
            settings.commandLineAccess = accessCheck()
            return settings
        }

        func save(_ settings: Settings) async throws(KnotError) { try await store.save(settings) }
        func changes() -> AsyncStream<Settings> { store.changes() }
    }

    private struct MacAppPresence: AppPresence {
        let bundleID: String

        var isAppRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }
    }

    /// Reads the model state in the tool's process without reserving or installing a model.
    private struct LocalSpeechReadiness: SpeechReadinessProbe {
        let settings: any SettingsStore

        func readiness() async -> TranscriberReadiness {
            guard SpeechTranscriber.isAvailable else { return .unavailable }
            let supported = Set(await SpeechTranscriber.supportedLocales.map(Self.key))
            let variant = (try? await settings.load().englishVariant) ?? .followRegion
            let locale = variant.resolve(region: Locale.current.region?.identifier, supported: supported)
            guard supported.contains(locale) else { return .unsupportedLocale }
            if await SpeechTranscriber.installedLocales.contains(where: { Self.key($0) == locale }) { return .ready }

            let module = SpeechTranscriber(
                locale: Locale(identifier: locale), transcriptionOptions: [], reportingOptions: [],
                attributeOptions: [.audioTimeRange])
            switch await AssetInventory.status(forModules: [module]) {
            case .installed: return .ready
            case .downloading: return .installing
            case .unsupported: return .unsupportedLocale
            case .supported: return .notInstalled
            @unknown default: return .notInstalled
            }
        }

        private static func key(_ locale: Locale) -> String {
            let language = locale.language.languageCode?.identifier ?? ""
            guard let region = locale.region?.identifier, !region.isEmpty else { return language }
            return "\(language)_\(region)"
        }
    }
#endif
