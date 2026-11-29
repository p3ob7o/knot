#if DEBUG
    import AppKit
    import KnotCore
    import KnotFakes
    import KnotUI
    import SwiftUI
    import Testing

    @MainActor
    struct GateWindowAccessibilityTests {
        @Test func followsInformalAccessibilityChildren() {
            let frame = NSRect(x: 0, y: 0, width: 200, height: 160)
            let window = InformalWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let identifier = "gate.synthetic.leaf"
            window.probe = InformalElement(
                children: [InformalElement(identifier: identifier, frame: window.frame.insetBy(dx: 10, dy: 10))])
            #expect(GateWindowAccessibility.scan(window, for: .identifier(identifier)).found)
        }

        @Test func excludesARowOutsideItsClipView() throws {
            let frame = NSRect(x: 0, y: 0, width: 240, height: 240)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let clip = NSClipView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
            let document = NSView(frame: frame)
            clip.documentView = document
            let content = try #require(window.contentView)
            content.addSubview(clip)
            let row = NSView(frame: NSRect(x: 10, y: 140, width: 160, height: 24))
            let identifier = "gate.synthetic.clipped-row"
            row.setAccessibilityIdentifier(identifier)
            document.addSubview(row)
            clip.scroll(to: .zero)

            let rowFrame = window.convertToScreen(row.convert(row.bounds, to: nil))
            try #require(!rowFrame.intersection(window.frame).isEmpty)
            try #require(row.bounds.intersection(row.visibleRect).isEmpty)
            #expect(!GateWindowAccessibility.scan(window, for: .identifier(identifier)).found)

            clip.scroll(to: NSPoint(x: 0, y: 120))
            try #require(!row.bounds.intersection(row.visibleRect).isEmpty)
            #expect(GateWindowAccessibility.scan(window, for: .identifier(identifier)).found)
        }

        @Test func findsTheLoadedEmptyStateAndTheInsertedRow() async throws {
            let root = FileManager.default.temporaryDirectory.appending(path: "KnotGateRows-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let environment = AppEnvironment.makePreview(root: root)
            let context = UIContext(thisDevice: environment.ids.make(), sync: .notInThisBuild)
            let stream = StreamViewModel(environment: environment, context: context)
            let frame = NSRect(x: 0, y: 0, width: 960, height: 640)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(
                rootView: NavigationSplitView {
                    StreamView(
                        stream: stream, search: SearchViewModel(environment: environment, context: context),
                        showsInlineSearch: false, open: { _ in }
                    )
                    .gateStreamAccessibility(enabled: true)
                    .listStyle(.sidebar)
                    .navigationSplitViewColumnWidth(min: 250, ideal: 300)
                } detail: {
                    Text("Details")
                })
            window.contentView?.frame = frame
            window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            // Ordering the transparent test window lets SwiftUI materialize its list rows.
            window.alphaValue = 0
            window.orderBack(nil)

            try #require(await finds(.identifier("stream.empty.loaded"), in: window))
            let title = "Synthetic gate row"
            let now = environment.clock.now()
            _ = try await environment.notes.record(
                NewCapture(
                    id: environment.ids.make(), kind: .typed,
                    origin: CaptureOrigin(source: .device(context.thisDevice), surface: .macWindow),
                    launchID: environment.ids.make(), placement: .newNote, startedAt: now, endedAt: now,
                    body: .text(title)))
            await stream.load()
            #expect(await finds(.text(title), in: window))
        }

        private func finds(_ match: GateWindowAccessibility.Match, in window: NSWindow) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < deadline {
                window.contentView?.layoutSubtreeIfNeeded()
                if GateWindowAccessibility.scan(window, for: match).found { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
    }

    private final class InformalWindow: NSWindow {
        var probe: Any?

        override func accessibilityChildren() -> [Any]? { probe.map { [$0] } }
    }

    private final class InformalElement: NSObject {
        private let identifier: String?
        private let frame: NSRect
        private let children: [Any]

        init(identifier: String? = nil, frame: NSRect = .zero, children: [Any] = []) {
            self.identifier = identifier
            self.frame = frame
            self.children = children
        }

        @objc(accessibilityChildren) func axChildren() -> [Any] { children }
        @objc(accessibilityIdentifier) func axIdentifier() -> String? { identifier }
        @objc(accessibilityFrame) func axFrame() -> NSRect { frame }
    }
#endif
