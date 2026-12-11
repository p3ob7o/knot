import AppKit
import Foundation
import KnotCore
import KnotUI
import SwiftUI
import Testing

#if DEBUG || KNOT_FAKES
    import KnotFakes

    /// Holds the end of a typed capture until the test lets it go: a slow save, during which
    /// the field takes no typing.
    actor EndGate {
        private var held = true
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard held else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            held = false
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// The preview engine, with each `end` held by a gate.
    struct HeldEndEngine: CaptureEngine {
        let base: any CaptureEngine
        let gate: EndGate

        func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState {
            try await base.begin(request)
        }

        func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState {
            try await base.update(capture, with: content)
        }

        func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState {
            await gate.wait()
            return try await base.end(capture)
        }

        func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState {
            try await base.discard(capture)
        }

        func states() -> AsyncStream<CaptureState> { base.states() }

        func live(_ capture: CaptureID) -> AsyncStream<LiveCaptureEvent> { base.live(capture) }

        func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
            -> RecordingPressOutcome
        {
            try await base.press(press, recording: request, action: action)
        }
    }

    /// A capture panel window that stands in for the window server. It never becomes key, so
    /// it never takes the keyboard from the app in front, and it never shows: it is ordered
    /// back, transparent, ignores the mouse and sits away from every screen. The test says
    /// whether it counts as key.
    final class TestPanelWindow: CapturePanelWindow {
        var testKey = false
        private var testVisible = false

        override init() {
            super.init()
            alphaValue = 0
            ignoresMouseEvents = true
            hasShadow = false
        }

        override var isVisible: Bool { testVisible }
        override var isKeyWindow: Bool { testKey }

        override func setFrame(_ frameRect: NSRect, display flag: Bool) {
            super.setFrame(NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: frameRect.size), display: flag)
        }

        override func makeKeyAndOrderFront(_ sender: Any?) {
            order()
            makeKey()
        }

        override func orderFrontRegardless() { order() }

        override func makeKey() {
            guard canBecomeKey else { return }
            testKey = true
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: self)
        }

        override func orderOut(_ sender: Any?) {
            testVisible = false
            testKey = false
            super.orderOut(sender)
        }

        private func order() {
            testVisible = true
            orderBack(nil)
        }
    }

    /// A window for a view under test: transparent, ignoring the mouse, ordered back and away
    /// from every screen. It is never key unless the test says so.
    final class TestKeyWindow: NSWindow {
        var testKey = false {
            didSet {
                if testKey { NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: self) }
            }
        }

        override var isKeyWindow: Bool { testKey }
        override var canBecomeKey: Bool { false }

        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

        static func hosting(
            _ view: some View, size: NSSize = NSSize(width: 640, height: 480), toolbar: Bool = false
        ) -> TestKeyWindow {
            let window = TestKeyWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            if toolbar { window.toolbar = NSToolbar() }
            window.contentView = NSHostingView(rootView: view)
            window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            return window
        }
    }

    @MainActor
    enum FocusProbe {
        /// The editable text fields in `window`, lowest last.
        static func fields(in window: NSWindow) -> [NSTextField] {
            func collect(_ view: NSView) -> [NSTextField] {
                if let field = view as? NSTextField { return field.isEditable ? [field] : [] }
                return view.subviews.flatMap(collect)
            }
            guard let content = window.contentView else { return [] }
            return collect(content).sorted {
                $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
            }
        }

        /// The capture field: the last element of the surface (docs/product-spec.md §7).
        static func captureField(in window: NSWindow) -> NSTextField? { fields(in: window).last }

        static func hasFocus(_ field: NSView?, in window: NSWindow) -> Bool {
            guard let field else { return false }
            return MacCaptureFocusRequest.responder(window.firstResponder, isIn: field)
        }

        static func eventually(
            within limit: Duration = .seconds(5), _ condition: @MainActor () -> Bool
        ) async -> Bool {
            let deadline = ContinuousClock.now + limit
            while ContinuousClock.now < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        /// Lets SwiftUI, AppKit and every retry of the focus request run, for a check that
        /// something did not happen.
        static func quiet() async {
            try? await Task.sleep(for: .milliseconds(800))
        }

        static func temporaryRoot(_ name: String) -> URL {
            FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID())")
        }
    }
#endif
