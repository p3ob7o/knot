import Foundation
import KnotCore
import KnotStore
import Synchronization

/// Subscribe and yield under the same lock so the initial value cannot race a change.
final class SyncStatusUpdates: Sendable {
    private struct State {
        var status = SyncStatus.off
        var listeners: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]
        var activePasses = 0
        var lastFailure: SyncDiagnosticsReport.Failure?
    }

    private let state = Mutex(State())
    let log: KnotLog

    init(log: KnotLog = KnotLog(.sync)) { self.log = log }

    var snapshot: (SyncStatus, SyncDiagnosticsReport.Failure?) {
        state.withLock { ($0.status, $0.lastFailure) }
    }

    func subscribe() -> AsyncStream<SyncStatus> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: SyncStatus.self)
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
        }
        state.withLock {
            $0.listeners[id] = continuation
            continuation.yield($0.status)
        }
        return stream
    }

    func publish(_ status: SyncStatus, repeatCurrent: Bool = false, diagnostics: SyncDiagnostics? = nil) {
        let changed = state.withLock {
            let changed = $0.status != status
            guard changed || repeatCurrent else { return false }
            $0.status = status
            for listener in $0.listeners.values { listener.yield(status) }
            return changed
        }
        if changed { logStatus(status, diagnostics: diagnostics) }
    }

    private func logStatus(_ status: SyncStatus, diagnostics: SyncDiagnostics?) {
        let words = SyncStatusWords(status)
        if let diagnostics {
            let pending = LogField.number("pending", diagnostics.pending)
            let success = LogField.flag("last_success_known", diagnostics.lastSyncAt != nil)
            if let error = words.error {
                log.log(.notice, words.event, pending, success, .code(error))
            } else {
                log.log(.notice, words.event, pending, success)
            }
        } else if case .sending(let remaining) = status {
            log.log(.notice, words.event, .number("pending", remaining))
        } else if let error = words.error {
            log.log(.notice, words.event, .code(error))
        } else {
            log.log(.notice, words.event)
        }
    }

    func beginPass() { state.withLock { $0.activePasses += 1 } }

    func endPass() { state.withLock { $0.activePasses -= 1 } }

    func recordWake(_ cause: SyncWakeCause) {
        let running = state.withLock { $0.activePasses > 0 }
        cause.log(to: log, passRunning: running)
    }

    func recordFailure(_ error: KnotError, at time: Date, retryDelay: TimeInterval? = nil) {
        state.withLock { $0.lastFailure = .init(error, at: time) }
        let code = LogField.code(error.code)
        // Do not use KnotLog.failure: its context can include a note and other identifiers.
        let milliseconds = retryDelay.map { Int(exactly: ($0 * 1000).rounded(.towardZero)) ?? Int.max }
        switch (error.context.engineCode, milliseconds) {
        case (let engineCode?, let delay?):
            log.log(
                .error, "sync_run_failed", code, .number("engine_code", engineCode), .number("retry_delay_ms", delay))
        case (let engineCode?, nil):
            log.log(.error, "sync_run_failed", code, .number("engine_code", engineCode))
        case (nil, let delay?):
            log.log(.error, "sync_run_failed", code, .number("retry_delay_ms", delay))
        case (nil, nil):
            log.log(.error, "sync_run_failed", code)
        }
    }
}
