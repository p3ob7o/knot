import AppKit
import SwiftUI

@main
enum KnotMacMain {
    @MainActor
    static func main() {
        #if DEBUG
            if TwoProcessGate.isEnabled {
                if ProcessInfo.processInfo.environment["KNOT_TWO_PROCESS_CLEANUP"] == "1" {
                    exit(TwoProcessGate.cleanUp() ? 0 : 1)
                }
                guard TwoProcessGate.syncIsOff else {
                    let message = "two-process: refused because sync could not be confirmed off in the shared group\n"
                    FileHandle.standardError.write(Data(message.utf8))
                    exit(1)
                }
            }
        #endif
        KnotMacApp.main()
    }
}

struct KnotMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window(MainWindowOpener.title, id: MainWindowOpener.sceneID) {
            MainWindow(shell: delegate.shell)
                .frame(minWidth: 420, minHeight: 320)
                #if DEBUG
                    .modifier(PreviewSettingsOpener(opens: delegate.shell.debugOpensCommandLineSettings))
                #endif
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    delegate.shell.mainWindowWillShow()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notice in
                    if let window = notice.object as? NSWindow, window.title == MainWindowOpener.title {
                        delegate.mainWindowClosed()
                    }
                }
        }
        .defaultSize(width: 960, height: 640)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(delegate.shell.isTestLaunch ? .presented : .suppressed)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New note") {
                    if !delegate.shell.panel.isKey, MainWindowOpener.window?.isKeyWindow == true {
                        delegate.shell.newNote()
                    } else {
                        delegate.shell.panel.showTyping()
                        delegate.shell.panel.newNote()
                    }
                }
                .keyboardShortcut("n", modifiers: .command)
                Button("Done") { delegate.shell.done() }
                    .keyboardShortcut(.return, modifiers: .command)
            }
            OpenSettingsCommands(delegate: delegate)
            CommandGroup(before: .windowList) {
                OpenMainWindowButton()
            }
        }

        Settings {
            MacSettings(shell: delegate.shell)
        }
    }
}

/// The AppKit menu bar action uses this command to open the SwiftUI scene even when
/// no other SwiftUI window exists.
struct OpenMainWindowButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(MainWindowOpener.title) {
            openWindow(id: MainWindowOpener.sceneID)
        }
        .keyboardShortcut("0", modifiers: .command)
    }
}

/// Commands are installed even when the main window is closed. Keep their scene action
/// available to AppKit's status menu and the floating panel.
private struct OpenSettingsCommands: Commands {
    @Environment(\.openSettings) private var openSettings
    let delegate: AppDelegate

    var body: some Commands {
        delegate.openSettings = openSettings
        return CommandGroup(replacing: .appSettings) {
            Button("Settings…", action: delegate.showSettings)
                .keyboardShortcut(",", modifiers: .command)
        }
    }
}

struct SettingsWindowReader: NSViewRepresentable {
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowReader { WindowReader(onChange: onChange) }
    func updateNSView(_ view: WindowReader, context: Context) {}

    final class WindowReader: NSView {
        private let onChange: (NSWindow?) -> Void

        init(onChange: @escaping (NSWindow?) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, window.isVisible else { return }
                onChange(window)
            }
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window)
        }

        @objc private func windowWillClose(_ notification: Notification) { onChange(nil) }
        @objc private func windowDidBecomeKey(_ notification: Notification) { onChange(window) }
    }
}
