import AppKit
import KnotUI
import SwiftUI

/// Puts the keyboard focus in a capture field, and keeps it there while the field briefly
/// refuses typing.
///
/// The field takes no typing from the moment an end is asked until it answers, and while a
/// recording runs (`NoteViewModel.fieldAcceptsTyping`). AppKit hands the focus of a disabled
/// field to its window, and SwiftUI drops a focus request made in that time, so after New note,
/// Done or a recording the field came back without the focus. This view asks AppKit itself once
/// the field takes typing again, and counts a request as met only when the focus is in the field.
///
/// It asks when it appears (`focusOnAppear`) and each time `request` changes, and waits while
/// the field refuses typing. It also gives the focus back to a field that lost it because the
/// field stopped taking typing, unless another control has taken the focus since. While
/// `allowed` is false it asks nothing and forgets what it waited for. With `requireKeyWindow` it
/// acts only in the key window, so it never moves the focus of a panel that is not taking the
/// keyboard.
///
/// It finds the field by its accessibility element or its capture-field identity (`Capture field`
/// label/identifier or `Type a thought` placeholder on the AppKit control), so it never focuses
/// a title or segment editor while waiting for the capture field to mount.
struct MacCaptureFocusRequest: NSViewRepresentable {
    var fieldReady: Bool
    var allowed: Bool
    var request: Int
    var focusOnAppear: Bool
    var requireKeyWindow: Bool
    var onFocused: (() -> Void)?

    init(
        fieldReady: Bool, allowed: Bool = true, request: Int = 0, focusOnAppear: Bool = true,
        requireKeyWindow: Bool = false, onFocused: (() -> Void)? = nil
    ) {
        self.fieldReady = fieldReady
        self.allowed = allowed
        self.request = request
        self.focusOnAppear = focusOnAppear
        self.requireKeyWindow = requireKeyWindow
        self.onFocused = onFocused
    }

    init(model: NoteViewModel, request: Int = 0, onFocused: (() -> Void)? = nil) {
        self.init(fieldReady: model.fieldAcceptsTyping, request: request, onFocused: onFocused)
    }

    func makeNSView(context: Context) -> FocusRequestView {
        let view = FocusRequestView(
            fieldReady: fieldReady, allowed: allowed, request: request, focusOnAppear: focusOnAppear,
            requireKeyWindow: requireKeyWindow)
        view.onFocused = onFocused
        return view
    }

    func updateNSView(_ view: FocusRequestView, context: Context) {
        view.onFocused = onFocused
        view.update(fieldReady: fieldReady, allowed: allowed, request: request, requireKeyWindow: requireKeyWindow)
    }

    private static let capturePlaceholder = "Type a thought"

    static func captureHasFocus(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView,
            responder is NSTextView || responder is NSTextField
        else { return false }
        if isCaptureInput(responder) { return true }
        if let editor = responder as? NSTextView, editor.isFieldEditor,
            let delegate = editor.delegate as? NSView
        {
            if isCaptureInput(delegate) { return true }
            if isNonCaptureInput(delegate) { return false }
        }
        guard !isNonCaptureInput(responder),
            let field = captureElement(in: window.contentView)
        else { return false }
        return matches(responder, field.accessibilityFrame(), in: window)
    }

    /// Whether `responder` is `field`, or edits it: a text field edits through its window's
    /// field editor, whose delegate is the field.
    static func responder(_ responder: NSResponder?, isIn field: NSView) -> Bool {
        guard let view = responder as? NSView else { return false }
        if view === field || view.isDescendant(of: field) { return true }
        if let editor = view as? NSTextView, editor.isFieldEditor, (editor.delegate as AnyObject?) === field {
            return true
        }
        return false
    }

    /// Whether AppKit can give `view` the focus now: a disabled control, or a text view that
    /// does not edit, refuses it, and `makeFirstResponder` still answers yes for it.
    static func takesFocus(_ view: NSView) -> Bool {
        !view.isHiddenOrHasHiddenAncestor && ((view as? NSControl)?.isEnabled ?? true)
            && ((view as? NSTextView)?.isEditable ?? true) && view.acceptsFirstResponder
    }

    private static func isCapturePlaceholder(_ view: NSView) -> Bool {
        guard let field = view as? NSTextField else { return false }
        return field.placeholderString == capturePlaceholder
            || field.placeholderAttributedString?.string == capturePlaceholder
    }

    static func isCaptureInput(_ view: NSView) -> Bool {
        isCaptureField(view) || isCapturePlaceholder(view)
    }

    /// True when `view` identifies itself as another editor (such as Title or a segment field),
    /// so stale accessibility geometry during a layout change can never match it as the capture field.
    static func isNonCaptureInput(_ view: NSView) -> Bool {
        if isCaptureInput(view) { return false }
        if let label = view.accessibilityLabel(), !label.isEmpty { return true }
        if let field = view as? NSTextField {
            if let placeholder = field.placeholderString, !placeholder.isEmpty { return true }
            if let placeholder = field.placeholderAttributedString?.string, !placeholder.isEmpty { return true }
        }
        return false
    }

    private static func isCaptureField(_ element: Any?) -> Bool {
        guard let element = element as? any NSAccessibilityProtocol else { return false }
        return element.accessibilityLabel() == "Capture field"
            || element.accessibilityIdentifier() == "Capture field"
    }

    private static func captureElement(in root: Any?, depth: Int = 0) -> (any NSAccessibilityProtocol)? {
        guard depth < 32, let element = root as? any NSAccessibilityProtocol else { return nil }
        if isCaptureField(element) { return element }
        for child in element.accessibilityChildren() ?? [] {
            if let field = captureElement(in: child, depth: depth + 1) { return field }
        }
        return nil
    }

    private static func matches(_ editor: NSView, _ field: NSRect, in window: NSWindow) -> Bool {
        let editorFrame = window.convertToScreen(editor.convert(editor.visibleRect, to: nil))
        return !field.isEmpty && editorFrame.contains(NSPoint(x: field.midX, y: field.midY))
    }

    /// The text inputs under `view`, in no particular order. A text field's own subviews, such
    /// as its field editor, are not inputs of their own.
    private static func textInputs(in view: NSView) -> [NSView] {
        guard !view.isHidden else { return [] }
        if let field = view as? NSTextField { return field.isEditable ? [field] : [] }
        if let text = view as? NSTextView { return !text.isFieldEditor && text.isEditable ? [text] : [] }
        return view.subviews.flatMap { textInputs(in: $0) }
    }

    final class FocusRequestView: NSView {
        var onFocused: (() -> Void)?
        private var fieldReady: Bool
        private var allowed: Bool
        private var request: Int
        private var requireKeyWindow: Bool
        /// A request not met yet: the first one, or one that `request` asked for.
        private(set) var wantsFocus: Bool
        /// The field lost the focus because it stopped taking typing, and gets it back.
        private(set) var restoresFocus = false
        /// The field that had the focus last, to tell when it loses it.
        private weak var focusedField: NSView?
        /// The field lost the focus during this turn of the run loop, maybe before this view
        /// heard that it stopped taking typing.
        private var lostFocusThisTurn = false
        private var attemptScheduled = false
        private var retries = 0
        private var responderObservation: NSKeyValueObservation?
        /// SwiftUI can enable the field a frame after the model allows typing. Retries cover
        /// that, and the window's updates retry after them.
        private static let retryLimit = 30
        private static let retryDelay = DispatchTimeInterval.milliseconds(16)

        init(fieldReady: Bool, allowed: Bool, request: Int, focusOnAppear: Bool, requireKeyWindow: Bool) {
            self.fieldReady = fieldReady
            self.allowed = allowed
            self.request = request
            self.requireKeyWindow = requireKeyWindow
            wantsFocus = focusOnAppear && allowed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        func update(fieldReady: Bool, allowed: Bool, request: Int, requireKeyWindow: Bool) {
            self.requireKeyWindow = requireKeyWindow
            var changed = false
            if fieldReady != self.fieldReady {
                changed = true
                if !fieldReady, let window, lostFocusThisTurn || fieldHasFocus(in: window) { restoresFocus = true }
                self.fieldReady = fieldReady
            }
            if request != self.request {
                changed = true
                self.request = request
                wantsFocus = true
            }
            if allowed != self.allowed {
                changed = true
                self.allowed = allowed
            }
            if !allowed {
                wantsFocus = false
                restoresFocus = false
            }
            if changed { retries = 0 }
            scheduleAttempt()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didUpdateNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            responderObservation = nil
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidUpdate(_:)), name: NSWindow.didUpdateNotification, object: window)
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowDidBecomeKey(_:)), name: NSWindow.didBecomeKeyNotification,
                object: window)
            responderObservation = window.observe(\.firstResponder, options: [.old, .new]) { [weak self] _, change in
                let old = change.oldValue ?? nil
                let new = change.newValue ?? nil
                MainActor.assumeIsolated { self?.firstResponderChanged(from: old, to: new) }
            }
            if fieldHasFocus(in: window) { focusedField = captureField(in: window) }
            scheduleAttempt()
        }

        @objc private func windowDidUpdate(_ notification: Notification) {
            scheduleAttempt()
        }

        @objc private func windowDidBecomeKey(_ notification: Notification) {
            retries = 0
            scheduleAttempt()
        }

        private func firstResponderChanged(from old: NSResponder?, to new: NSResponder?) {
            guard let window else { return }
            if new is NSText || new is NSTextField, let field = captureField(in: window),
                MacCaptureFocusRequest.responder(new, isIn: field)
            {
                focusedField = field
                return
            }
            let lostField = focusedField.map { MacCaptureFocusRequest.responder(old, isIn: $0) } ?? false
            if lostField { focusedField = nil }
            guard focusIsFree(in: window) else {
                // Another control took the focus, and keeps it.
                restoresFocus = false
                return
            }
            guard lostField else { return }
            if !fieldReady, allowed { restoresFocus = true }
            lostFocusThisTurn = true
            DispatchQueue.main.async { [weak self] in self?.lostFocusThisTurn = false }
        }

        private func scheduleAttempt() {
            guard !attemptScheduled, wantsFocus || restoresFocus, window != nil else { return }
            attemptScheduled = true
            DispatchQueue.main.async { [weak self] in self?.attempt() }
        }

        private func attempt() {
            attemptScheduled = false
            guard wantsFocus || restoresFocus, allowed, fieldReady, let window else { return }
            // A window that is not key asks again when it becomes key.
            guard !requireKeyWindow || window.isKeyWindow else { return }
            guard let field = captureField(in: window) else {
                retry()
                return
            }
            if MacCaptureFocusRequest.responder(window.firstResponder, isIn: field) {
                focused(field)
                return
            }
            if !wantsFocus, !focusIsFree(in: window, field: field) {
                restoresFocus = false
                return
            }
            guard MacCaptureFocusRequest.takesFocus(field) else {
                retry()
                return
            }
            window.initialFirstResponder = field
            if window.makeFirstResponder(field), MacCaptureFocusRequest.responder(window.firstResponder, isIn: field) {
                focused(field)
            } else {
                retry()
            }
        }

        private func focused(_ field: NSView) {
            wantsFocus = false
            restoresFocus = false
            retries = 0
            focusedField = field
            onFocused?()
        }

        private func retry() {
            guard !attemptScheduled, retries < Self.retryLimit else { return }
            retries += 1
            attemptScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in self?.attempt() }
        }

        private func fieldHasFocus(in window: NSWindow) -> Bool {
            guard let field = captureField(in: window) else { return false }
            return MacCaptureFocusRequest.responder(window.firstResponder, isIn: field)
        }

        /// No control holds the focus: the window does, or a view that holds the field, such
        /// as the hosting view.
        private func focusIsFree(in window: NSWindow, field: NSView? = nil) -> Bool {
            guard let responder = window.firstResponder, responder !== window else { return true }
            guard let view = responder as? NSView else { return false }
            return isDescendant(of: view) || field?.isDescendant(of: view) == true
        }

        private func captureField(in window: NSWindow) -> NSView? {
            guard let content = window.contentView else { return nil }
            // An input in a scroll view counts by where the scroll view is, so a field scrolled
            // out of sight still counts inside this view's column, while toolbar inputs do not.
            let anchor = convert(bounds, to: nil)
            let inputs = MacCaptureFocusRequest.textInputs(in: content).filter { input in
                let place = input.enclosingScrollView ?? input
                let frame = place.convert(place.bounds, to: nil)
                return anchor.contains(NSPoint(x: frame.midX, y: frame.midY))
            }
            // Prefer direct capture-field identity over accessibility geometry so a stale frame
            // during a note switch or layout pass can never steal focus into Title or a segment.
            if let direct =
                inputs
                .filter({ MacCaptureFocusRequest.isCaptureInput($0) })
                .min(by: { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY })
            {
                return direct
            }
            if let element = MacCaptureFocusRequest.captureElement(in: content) {
                let frame = element.accessibilityFrame()
                if let field = inputs.first(where: {
                    !MacCaptureFocusRequest.isNonCaptureInput($0)
                        && MacCaptureFocusRequest.matches($0, frame, in: window)
                }) {
                    return field
                }
            }
            return nil
        }
    }
}
