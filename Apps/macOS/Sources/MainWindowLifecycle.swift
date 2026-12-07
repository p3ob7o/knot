import KnotCore
import KnotUI

/// Owns the Mac main window's recording subscriptions and capture-surface resets across window
/// close and reopen. Keeping observation here ensures a stop broadcast while the main window is
/// closed still reaches the displayed model.
@MainActor
final class MainWindowLifecycle {
    private let capture: NoteViewModel
    private let onResetToCapture: () -> Void
    private var captureObserver: Task<Void, Never>?
    private var openNote: NoteViewModel?
    private var openNoteObserver: Task<Void, Never>?
    private var needsResetOnNextShow = true

    init(capture: NoteViewModel, onResetToCapture: @escaping () -> Void) {
        self.capture = capture
        self.onResetToCapture = onResetToCapture
    }

    func startObservingCapture() {
        guard captureObserver == nil else { return }
        captureObserver = Task { [capture] in
            await capture.observeRecordings(announceStart: false, shouldAnnounceStop: { _ in false })
        }
    }

    func trackOpenNote(_ model: NoteViewModel?) {
        openNoteObserver?.cancel()
        openNoteObserver = nil
        openNote = model
        if let model {
            openNoteObserver = Task {
                await model.observeRecordings(announceStart: false, shouldAnnounceStop: { _ in false })
            }
        }
    }

    func windowClosed() {
        needsResetOnNextShow = true
        resetIfIdle()
    }

    func windowWillShow() {
        guard needsResetOnNextShow else { return }
        needsResetOnNextShow = false
        resetIfIdle()
    }

    func stopObserving() {
        captureObserver?.cancel()
        captureObserver = nil
        openNoteObserver?.cancel()
        openNoteObserver = nil
    }

    private func resetIfIdle() {
        let displayed = openNote ?? capture
        guard displayed.mode == .capture, displayed.recording == .idle else { return }
        if openNote != nil, displayed.fieldText.isEmpty {
            trackOpenNote(nil)
            onResetToCapture()
        }
        capture.prepareNewCapture()
        openNote?.prepareNewCapture()
    }
}
