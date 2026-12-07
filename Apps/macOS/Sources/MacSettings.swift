import AVFoundation
import AppKit
import Carbon
import KnotApp
import KnotCore
import KnotUI
import ServiceManagement
import SwiftUI

struct MacSettings: View {
    let shell: Shell
    @State private var destination: SettingsRow?
    @State private var permission = MacMicrophone.status

    private var model: SettingsViewModel { shell.settingsModel }

    static func makeModel(for shell: Shell) -> SettingsViewModel {
        var environment = shell.environment
        if !shell.isTestLaunch {
            environment.settings = MacDeviceSettings(settings: environment.settings, gates: environment.gates)
        }
        return SettingsViewModel(environment: environment, context: shell.composition.context, platform: .mac)
    }

    var body: some View {
        Form {
            Section {
                ForEach(model.rows.filter { !isDestination($0) && ($0 != .commandLineAccess || commandLineAvailable) })
                {
                    setting($0)
                        .disabled(!model.isAvailable)
                }
                if permission != .authorized {
                    LabeledContent("Microphone") {
                        if permission == .notDetermined {
                            Button("Allow microphone…") {
                                Task { permission = await MacMicrophone.request() }
                            }
                        } else {
                            Button("Open Settings", action: MacMicrophone.openPrivacySettings)
                        }
                    }
                }
                if SMAppService.mainApp.status == .requiresApproval {
                    Button("Open Login Items…", action: SMAppService.openSystemSettingsLoginItems)
                }
            } footer: {
                VStack(alignment: .leading) {
                    if !model.isAvailable {
                        Text("Settings can’t be read right now.")
                    }
                    if let note = model.cleanupNote { Text(note) }
                    if commandLineAvailable {
                        if model.settings.commandLineAccess { CommandLineInstructions() }
                    } else {
                        Text("Command-line access is unavailable in this build.")
                    }
                }
                .foregroundStyle(.secondary)
            }
            Section {
                ForEach(model.rows.filter(isDestination)) { row in
                    setting(row)
                        .disabled(!model.isAvailable && row != .about)
                }
            } footer: {
                if model.saveProblem != nil {
                    Label("That change couldn’t be saved.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 640)
        .task { await model.load() }
        .task { await model.observeSync() }
        .background {
            SettingsWindowReader { window in
                shell.settingsWindowOpen = window != nil
                if window == nil { shell.settingsShowsRecentlyDeleted = false }
            }
        }
        .onChange(of: destination) { _, current in
            shell.settingsShowsRecentlyDeleted = current == .recentlyDeleted
            if current == .recentlyDeleted { shell.showsRecentlyDeleted = false }
        }
        .onChange(of: shell.showsRecentlyDeleted) { _, shown in
            if shown, destination == .recentlyDeleted { destination = nil }
        }
        .task(id: shell.observesRecentlyDeletedInSettings) {
            if shell.observesRecentlyDeletedInSettings { await shell.recentlyDeleted.observeStore() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permission = MacMicrophone.status
            Task { await model.load() }
        }
        .sheet(item: $destination, onDismiss: reload) { row in
            switch row {
            case .hotkey:
                HotkeyPicker(recording: shell.recording)
            case .exportAll:
                MacNotesExport(environment: shell.environment, attachmentMetadata: shell.composition.attachmentMetadata)
            case .recentlyDeleted:
                MacRecentlyDeleted(model: shell.recentlyDeleted)
            case .about:
                MacAbout(app: shell.composition, prepareRestore: shell.prepareRestore)
            default:
                EmptyView()
            }
        }
    }

    private var commandLineAvailable: Bool { shell.environment.gates.isOpen(.commandLine) }

    private func isDestination(_ row: SettingsRow) -> Bool {
        row == .exportAll || row == .recentlyDeleted || row == .about
    }

    @ViewBuilder
    private func setting(_ row: SettingsRow) -> some View {
        switch row {
        case .appendWindow:
            Stepper(
                value: binding(model.settings.appendWindow.minutes, model.setAppendWindow),
                in: 0...AppendWindow.maximumMinutes
            ) {
                LabeledContent(row.title, value: model.appendWindowText)
            }
        case .cleanup:
            Toggle(row.title, isOn: binding(model.settings.cleanupEnabled, model.setCleanupEnabled))
        case .englishVariant:
            Picker(row.title, selection: binding(model.settings.englishVariant, model.setEnglishVariant)) {
                ForEach(SettingsViewModel.englishVariants, id: \.self) { variant in
                    Text(SettingsViewModel.label(of: variant)).tag(variant)
                }
            }
        case .sync:
            Toggle(row.title, isOn: binding(model.settings.syncEnabled ?? false, model.setSyncEnabled))
            SettingsSyncStatusView(model.syncState)
        case .hotkey:
            Button {
                destination = row
            } label: {
                LabeledContent(row.title, value: model.hotkeyText)
            }
        case .launchAtLogin:
            Toggle(row.title, isOn: binding(model.settings.launchAtLogin, model.setLaunchAtLogin))
        case .commandLineAccess:
            Toggle(row.title, isOn: binding(model.settings.commandLineAccess, model.setCommandLineAccess))
        case .exportAll, .recentlyDeleted, .about:
            let count = row == .recentlyDeleted ? shell.recentlyDeleted.items.count : 0
            Button {
                destination = row
            } label: {
                HStack {
                    Text(row.title)
                    Spacer()
                    if count > 0 {
                        Text(count, format: .number)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if row != .exportAll {
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(row.title), isEnabled: count > 0)
            .accessibilityValue(Text(count, format: .number), isEnabled: count > 0)
        }
    }

    private func binding<Value>(_ value: Value, _ set: @escaping @MainActor (Value) async -> Void) -> Binding<Value> {
        Binding(get: { value }, set: { newValue in Task { await set(newValue) } })
    }

    private func reload() { Task { await model.load() } }
}

enum MacMicrophone {
    static var status: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    static func request() async -> AVAuthorizationStatus {
        if ProcessSigns.current.holding.isEmpty {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        return status
    }

    @MainActor
    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// The shared form hands its settings save here. A failed registration leaves the previous
/// setting in place. The OS's status remains authoritative after System Settings changes.
@MainActor
private final class MacDeviceSettings: SettingsStore {
    let settings: any SettingsStore
    let gates: any FeatureGates

    init(settings: any SettingsStore, gates: any FeatureGates) {
        self.settings = settings
        self.gates = gates
    }

    func load() async throws(KnotError) -> KnotCore.Settings {
        var value = try await settings.load()
        let status = SMAppService.mainApp.status
        value.launchAtLogin = status == .enabled || status == .requiresApproval
        if !gates.isOpen(.commandLine) { value.commandLineAccess = false }
        return value
    }

    func save(_ next: KnotCore.Settings) async throws(KnotError) {
        guard !next.commandLineAccess || gates.isOpen(.commandLine) else { throw .accessOff }
        let earlier = try await load()
        let changesLogin = earlier.launchAtLogin != next.launchAtLogin
        if changesLogin { try setLogin(next.launchAtLogin) }
        do {
            var merged = next
            // The shortcut picker saves independently. The form has no shortcut editing row.
            merged.hotkey = (try await settings.load()).hotkey
            try await settings.save(merged)
        } catch {
            if changesLogin { try? setLogin(earlier.launchAtLogin) }
            throw error
        }
    }

    nonisolated func changes() -> AsyncStream<KnotCore.Settings> { settings.changes() }

    private func setLogin(_ enabled: Bool) throws(KnotError) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            throw .unexpected
        }
    }
}

private struct CommandLineInstructions: View {
    private var tool: URL? {
        let name = LiveConfiguration.currentFlavour() == .milestone ? "knot-cli" : "knot-dev"
        return Bundle.main.url(forAuxiliaryExecutable: name)
    }

    var body: some View {
        if let tool {
            VStack(alignment: .leading, spacing: 8) {
                Text("Paste this into zsh or Bash to install the command and add it to your PATH.")
                commandLine(shim(tool.path), label: "Copy shell command")
                Text("Run this from your project folder to register Knot with Claude Code.")
                commandLine(
                    "claude mcp add --scope local --transport stdio \(command) -- \(quoted(tool.path)) mcp",
                    label: "Copy MCP command")
                Text("For other unsandboxed MCP clients, use this executable and the argument `mcp`.")
                commandLine(tool.path, label: "Copy executable path")
            }
            .font(.callout)
        }
    }

    private var command: String { LiveConfiguration.currentFlavour() == .milestone ? "knot" : "knot-dev" }

    private func shim(_ path: String) -> String {
        return "mkdir -p \"$HOME/.local/bin\" && printf '%s\\n' '#!/bin/sh' "
            + quoted("exec \(quoted(path)) \"$@\"")
            + " > \"$HOME/.local/bin/\(command)\" && chmod +x \"$HOME/.local/bin/\(command)\""
            + " && { if [ -n \"${ZSH_VERSION:-}\" ]; then knot_profile=\"${ZDOTDIR:-$HOME}/.zshrc\"; "
            + "elif [ -f \"$HOME/.bash_profile\" ] && [ -r \"$HOME/.bash_profile\" ]; then knot_profile=\"$HOME/.bash_profile\"; "
            + "elif [ -f \"$HOME/.bash_login\" ] && [ -r \"$HOME/.bash_login\" ]; then knot_profile=\"$HOME/.bash_login\"; "
            + "elif [ -f \"$HOME/.profile\" ] && [ -r \"$HOME/.profile\" ]; then knot_profile=\"$HOME/.profile\"; "
            + "else knot_profile=\"$HOME/.bash_profile\"; fi; "
            + "knot_path_line='export PATH=\"$HOME/.local/bin:$PATH\"'; "
            + "{ grep -qxF \"$knot_path_line\" \"$knot_profile\" 2>/dev/null || printf '\\n%s\\n' \"$knot_path_line\" >> \"$knot_profile\"; }; }"
            + " && export PATH=\"$HOME/.local/bin:$PATH\""
    }

    private func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private func commandLine(_ line: String, label: String) -> some View {
        HStack(alignment: .top) {
            Text(verbatim: line).font(.caption.monospaced()).textSelection(.enabled)
            Spacer()
            Button(label, systemImage: "document.on.document") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(line, forType: .string)
            }
            .labelStyle(.iconOnly)
            .help(label)
        }
    }
}

private struct HotkeyPicker: View {
    @Environment(\.dismiss) private var dismiss
    let recording: MacCaptureCoordinator
    @State private var listening = false
    @State private var saving = false
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Hotkey").font(.headline)
            Text("Tap to type. Hold for 250 ms to record. Release to stop.")
            Text("Choose a function key or press a key with a modifier.")
                .foregroundStyle(.secondary)
            if invalid {
                Text("A shortcut needs a function key or a key with a modifier.")
            } else if let problem = recording.shortcutProblem {
                Text(problem)
            }
            if listening { Text("Press a shortcut now.").accessibilityAddTraits(.updatesFrequently) }
            HStack {
                Button(listening ? "Cancel recording" : "Record shortcut") { listening.toggle() }
                    .disabled(saving)
                if recording.shortcut != nil {
                    Button("Clear shortcut") { save(nil) }.disabled(saving)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(HotkeyEventReader(listening: listening && !saving, onKey: keyPressed))
    }

    private func keyPressed(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.keyCode == UInt16(kVK_Escape), Hotkey.Modifiers(eventFlags: event.modifierFlags).isEmpty {
            listening = false
            return
        }
        do {
            let shortcut = try Hotkey(event: event)
            invalid = false
            save(shortcut)
        } catch {
            invalid = true
        }
    }

    private func save(_ shortcut: Hotkey?) {
        saving = true
        Task {
            let saved = await recording.saveShortcut(shortcut)
            saving = false
            if saved { dismiss() }
        }
    }
}

private struct HotkeyEventReader: NSViewRepresentable {
    let listening: Bool
    let onKey: (NSEvent) -> Void

    func makeNSView(context: Context) -> KeyReader { KeyReader() }

    func updateNSView(_ view: KeyReader, context: Context) {
        view.listen(listening ? onKey : nil)
    }

    static func dismantleNSView(_ view: KeyReader, coordinator: ()) { view.listen(nil) }

    final class KeyReader: NSView {
        private var monitor: Any?
        private var action: ((NSEvent) -> Void)?

        func listen(_ action: ((NSEvent) -> Void)?) {
            self.action = action
            if action == nil {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, let window, event.window === window else { return event }
                    self.action?(event)
                    return nil
                }
            }
        }
    }
}
