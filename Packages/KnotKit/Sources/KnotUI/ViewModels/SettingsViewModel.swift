import Foundation
import KnotCore
import Observation

#if os(macOS)
    import Carbon.HIToolbox
#endif

/// Which device the settings are for: the list differs (docs/product-spec.md §11).
public enum SettingsPlatform: String, Hashable, Sendable, CaseIterable {
    case iPhone
    case iPad
    case mac
}

/// A row of Settings. This is the complete list (docs/product-spec.md §11).
public enum SettingsRow: String, Hashable, Sendable, CaseIterable, Identifiable {
    case appendWindow
    case cleanup
    case englishVariant
    case sync
    case hotkey
    case launchAtLogin
    case commandLineAccess
    case exportAll
    case recentlyDeleted
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .appendWindow: localized("Append window")
        case .cleanup: localized("Clean up transcripts")
        case .englishVariant: localized("English variant")
        case .sync: localized("iCloud sync")
        case .hotkey: localized("Hotkey")
        case .launchAtLogin: localized("Launch at login")
        case .commandLineAccess: localized("Command-line access")
        case .exportAll: localized("Export all notes…")
        case .recentlyDeleted: localized("Recently deleted")
        case .about: localized("About")
        }
    }
}

/// The status the iCloud sync row can show, without exposing CloudKit errors.
public enum SettingsSyncState: Hashable, Sendable, CaseIterable {
    case off
    case upToDate
    case syncing
    case error
    case storageFull
    case noAccount

    public init(_ status: SyncStatus) {
        switch status {
        case .off: self = .off
        case .idle: self = .upToDate
        case .fetching, .sending: self = .syncing
        case .failed(KnotError.syncQuotaExceeded.code): self = .storageFull
        case .failed(KnotError.syncSignedOut.code), .paused(.signedOut): self = .noAccount
        case .failed, .paused, .waiting: self = .error
        }
    }

    public var label: String {
        switch self {
        case .off: localized("Off")
        case .upToDate: localized("Up to date")
        case .syncing: localized("Syncing…")
        case .error: localized("Sync paused. Your notes are kept on this device.")
        case .storageFull: localized("iCloud storage is full. Your notes and recordings are kept on this device.")
        case .noAccount: localized("Sign in to iCloud to sync your notes.")
        }
    }
}

/// Settings (docs/product-spec.md §11 and §12).
@MainActor
@Observable
public final class SettingsViewModel {
    public private(set) var settings: Settings = .defaults
    /// False when the settings cannot be read: the rows show the defaults and do not change.
    public private(set) var isAvailable = false
    /// Why cleanup cannot run on this device, which its row says, or `nil` when it can.
    public private(set) var cleanupNote: String?
    public private(set) var saveProblem: ErrorCode?
    /// Whether the person may turn sync on here: the build can sync and its gate is open.
    public private(set) var offersSync = false
    public private(set) var syncState: SettingsSyncState = .off

    /// Whether iCloud sync is effectively turned on. When the preference has not been
    /// explicitly set, follows the live sync status or initial iCloud availability.
    public var isSyncEnabled: Bool {
        if let explicit = settings.syncEnabled { return explicit }
        switch syncState {
        case .upToDate, .syncing, .error, .storageFull:
            return true
        case .noAccount:
            return false
        case .off:
            if case .available(let signedIn) = context.sync { return signedIn }
            return false
        }
    }

    public let platform: SettingsPlatform
    private let environment: AppEnvironment
    private let context: UIContext
    private let liveActivitiesEnabled: Bool?

    /// - Parameter liveActivitiesEnabled: on iPhone and iPad, whether Live Activities are on,
    ///   which the app shell reads from ActivityKit; `nil` where it does not apply.
    public init(
        environment: AppEnvironment, context: UIContext, platform: SettingsPlatform, liveActivitiesEnabled: Bool? = nil
    ) {
        self.environment = environment
        self.context = context
        self.platform = platform
        self.liveActivitiesEnabled = liveActivitiesEnabled
    }

    /// The rows on this device, in order.
    public var rows: [SettingsRow] {
        var rows: [SettingsRow] = [.appendWindow, .cleanup, .englishVariant]
        if offersSync { rows.append(.sync) }
        if platform == .mac { rows += [.hotkey, .launchAtLogin, .commandLineAccess] }
        rows += [.exportAll, .recentlyDeleted, .about]
        return rows
    }

    /// If Live Activities are off, Settings says that recording from the Lock Screen will open
    /// Knot instead (docs/product-spec.md §12).
    public var lockScreenNote: String? {
        guard platform != .mac, liveActivitiesEnabled == false else { return nil }
        return localized("Live Activities are off, so recording from the Lock Screen opens Knot first.")
    }

    /// The append window, said in words.
    public var appendWindowText: String {
        let minutes = settings.appendWindow.minutes
        if minutes == 0 { return localized("Off: every capture is its own note") }
        return minutes == 1 ? localized("1 minute") : localized("\(minutes) minutes")
    }

    /// The choices the English variant offers. The device's region comes first.
    public static let englishVariants: [EnglishVariant] = [
        .followRegion, .locale("en_US"), .locale("en_GB"), .locale("en_AU"), .locale("en_CA"), .locale("en_IE"),
        .locale("en_IN"), .locale("en_NZ"), .locale("en_ZA"),
    ]

    public static func label(of variant: EnglishVariant, locale: Locale = .current) -> String {
        switch variant {
        case .followRegion: return localized("Follow the region")
        case .locale("en_US"): return localized("US")
        case .locale("en_GB"): return localized("UK")
        case .locale(let identifier):
            if let region = Locale(identifier: identifier).region?.identifier,
                let name = locale.localizedString(forRegionCode: region)
            {
                return name
            }
            return locale.localizedString(forIdentifier: identifier) ?? identifier
        case .unknown(let raw): return raw
        }
    }

    /// The Mac hotkey, said in words, or that none is chosen yet.
    public var hotkeyText: String {
        guard let hotkey = settings.hotkey else { return localized("Not chosen") }
        var text = ""
        if hotkey.modifiers.contains(.control) { text += "⌃" }
        if hotkey.modifiers.contains(.option) { text += "⌥" }
        if hotkey.modifiers.contains(.command) { text += "⌘" }
        if hotkey.modifiers.contains(.shift) { text += "⇧" }
        return text + Self.hotkeyLabel(hotkey.keyCode)
    }

    static func hotkeyLabel(
        _ code: UInt16,
        translatePrintable: @MainActor (UInt16) -> String? = defaultPrintableKeyLabel
    ) -> String {
        switch code {
        case 0x31: return localized("Space")
        case 0x24: return localized("Return")
        case 0x30: return localized("Tab")
        case 0x35: return localized("Escape")
        case 0x33: return localized("Delete")
        case 0x75: return localized("Forward Delete")
        case 0x7B: return "←"
        case 0x7C: return "→"
        case 0x7E: return "↑"
        case 0x7D: return "↓"
        default:
            if let function = functionKeys[code] { return function }
            if let translated = translatePrintable(code), !translated.isEmpty { return translated }
            return ansiFallbackKeys[code] ?? localized("Key \(Int(code))")
        }
    }

    private static func defaultPrintableKeyLabel(_ code: UInt16) -> String? {
        #if os(macOS)
            let sources = [
                TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
            ]
            for source in sources.compactMap({ $0 }) {
                guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { continue }
                let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
                if let label = translateKeyCode(code, in: data) { return label }
            }
        #endif
        return nil
    }

    #if os(macOS)
        private static func translateKeyCode(_ code: UInt16, in layoutData: Data) -> String? {
            layoutData.withUnsafeBytes { bytes in
                guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                    return nil
                }
                var deadKeyState: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, chars.count, &length, &chars)
                guard status == noErr, length > 0 else { return nil }
                let text = String(utf16CodeUnits: chars, count: length)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text.uppercased()
            }
        }
    #endif

    private static let functionKeys: [UInt16: String] = [
        0x7A: "F1",
        0x78: "F2",
        0x63: "F3",
        0x76: "F4",
        0x60: "F5",
        0x61: "F6",
        0x62: "F7",
        0x64: "F8",
        0x65: "F9",
        0x6D: "F10",
        0x67: "F11",
        0x6F: "F12",
        0x69: "F13",
        0x6B: "F14",
        0x71: "F15",
        0x6A: "F16",
        0x40: "F17",
        0x4F: "F18",
        0x50: "F19",
        0x5A: "F20",
    ]

    // Fallback for platforms without Carbon TIS keyboard layout tables.
    private static let ansiFallbackKeys: [UInt16: String] = [
        0x18: "=",
        0x1B: "-",
        0x1E: "]",
        0x21: "[",
        0x27: "'",
        0x29: ";",
        0x2A: "\\",
        0x2B: ",",
        0x2C: "/",
        0x2F: ".",
        0x32: "`",
        0x00: "A",
        0x0B: "B",
        0x08: "C",
        0x02: "D",
        0x0E: "E",
        0x03: "F",
        0x05: "G",
        0x04: "H",
        0x22: "I",
        0x26: "J",
        0x28: "K",
        0x25: "L",
        0x2E: "M",
        0x2D: "N",
        0x1F: "O",
        0x23: "P",
        0x0C: "Q",
        0x0F: "R",
        0x01: "S",
        0x11: "T",
        0x20: "U",
        0x09: "V",
        0x0D: "W",
        0x07: "X",
        0x10: "Y",
        0x06: "Z",
        0x1D: "0",
        0x12: "1",
        0x13: "2",
        0x14: "3",
        0x15: "4",
        0x17: "5",
        0x16: "6",
        0x1A: "7",
        0x1C: "8",
        0x19: "9",
    ]

    public func load() async {
        do {
            settings = try await environment.settings.load()
            isAvailable = true
        } catch {
            settings = .defaults
            isAvailable = false
        }
        offersSync = context.sync != .notInThisBuild && environment.gates.isOpen(.sync)
        cleanupNote =
            switch await environment.cleaner.availability() {
            case .available: nil
            case .notReady: localized("The cleanup model is still downloading.")
            case .unavailable(.deviceNotEligible): localized("This device can’t clean up transcripts.")
            case .unavailable(.appleIntelligenceOff): localized("Turn on Apple Intelligence to clean up transcripts.")
            case .unavailable(.unsupportedLanguage): localized("Cleanup doesn’t support this language.")
            case .unavailable: localized("Cleanup isn’t available on this device.")
            }
    }

    /// Follows changes from sync and from other surfaces.
    public func observeChanges() async {
        for await changed in environment.settings.changes() {
            settings = changed
        }
    }

    public func observeSync() async {
        guard context.sync != .notInThisBuild else { return }
        for await status in environment.sync.statusUpdates() {
            syncState = SettingsSyncState(status)
        }
    }

    public func setAppendWindow(minutes: Int) async {
        guard let window = try? AppendWindow(minutes: minutes) else { return }
        await change { $0.appendWindow = window }
    }

    public func setCleanupEnabled(_ enabled: Bool) async {
        await change { $0.cleanupEnabled = enabled }
    }

    public func setEnglishVariant(_ variant: EnglishVariant) async {
        await change { $0.englishVariant = variant }
    }

    public func setSyncEnabled(_ enabled: Bool) async {
        guard offersSync else { return }
        await change { $0.syncEnabled = enabled }
    }

    public func setLaunchAtLogin(_ enabled: Bool) async {
        guard platform == .mac else { return }
        await change { $0.launchAtLogin = enabled }
    }

    public func setCommandLineAccess(_ enabled: Bool) async {
        guard platform == .mac else { return }
        await change { $0.commandLineAccess = enabled }
    }

    /// Saves a change whole. A save that fails leaves the settings as they were, and says so.
    private func change(_ edit: (inout Settings) -> Void) async {
        guard isAvailable else { return }
        var next = settings
        edit(&next)
        guard next != settings else { return }
        do {
            try await environment.settings.save(next)
            settings = next
            saveProblem = nil
        } catch {
            saveProblem = error.code
        }
    }
}
