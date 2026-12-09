import AppKit

@MainActor
final class MacMenuBar: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let newNote: () -> Void
    private let open: () -> Void
    private let settings: () -> Void
    private let hotkeyHint: () -> String?
    private let hotkeyItem = NSMenuItem()

    init(
        newNote: @escaping () -> Void, open: @escaping () -> Void,
        settings: @escaping () -> Void, hotkeyHint: @escaping () -> String?
    ) {
        self.newNote = newNote
        self.open = open
        self.settings = settings
        self.hotkeyHint = hotkeyHint
        super.init()
        setRecording(false)
        let menu = NSMenu()
        menu.delegate = self
        hotkeyItem.isEnabled = false
        hotkeyItem.isHidden = true
        menu.addItem(hotkeyItem)
        menu.addItem(makeItem("New note", #selector(newNoteFromMenu)))
        menu.addItem(makeItem("Open \(MainWindowOpener.title)", #selector(openFromMenu)))
        menu.addItem(makeItem("Settings…", #selector(settingsFromMenu), key: ","))
        menu.addItem(.separator())
        menu.addItem(makeItem("Quit \(MainWindowOpener.title)", #selector(quitFromMenu), key: "q"))
        item.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        if let hint = hotkeyHint() {
            hotkeyItem.title = String(localized: "Hotkey: \(hint)")
            hotkeyItem.isHidden = false
        } else {
            hotkeyItem.isHidden = true
        }
    }

    func setRecording(_ recording: Bool) {
        let image =
            recording
            ? NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            : NSImage(named: "KnotMark")
        image?.isTemplate = true
        image?.size = NSSize(width: 16, height: 16)
        item.button?.image = image
        item.button?.setAccessibilityLabel(
            recording ? "\(MainWindowOpener.title), recording" : MainWindowOpener.title)
    }

    private func makeItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.target = self
        return menuItem
    }

    @objc private func newNoteFromMenu() { newNote() }
    @objc private func openFromMenu() { open() }
    @objc private func settingsFromMenu() { settings() }
    @objc private func quitFromMenu() { NSApp.terminate(nil) }
}
