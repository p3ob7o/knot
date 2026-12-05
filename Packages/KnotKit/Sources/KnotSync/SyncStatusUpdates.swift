import Foundation
import KnotCore
import KnotStore
import Synchronization

/// Subscribe and yield under the same lock so the initial value cannot race a change.
final class SyncStatusUpdates: Sendable {
    private struct State {
        var status = SyncStatus.off
        var listeners: [UUID: AsyncStream<SyncStatus>.Continuation] = [:]
        var pending: Int?
        var lastSuccessKnown = false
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
        state.withLock {
            // Only reuse values the sync path already read. Reporting must never introduce
            // another store read or suspension into a transition.
            if let diagnostics {
                $0.pending = diagnostics.pending
                $0.lastSuccessKnown = diagnostics.lastSyncAt != nil
            }
            if case .sending(let remaining) = status { $0.pending = remaining }
            if $0.status != status {
                logStatus(status, pending: $0.pending, lastSuccessKnown: $0.lastSuccessKnown)
            } else if !repeatCurrent {
                return
            }
            $0.status = status
            for listener in $0.listeners.values { listener.yield(status) }
        }
    }

    private func logStatus(_ status: SyncStatus, pending: Int?, lastSuccessKnown: Bool) {
        let words = SyncStatusWords(status)
        let success = LogField.flag("last_success_known", lastSuccessKnown)
        switch (pending, words.error) {
        case (let count?, let code?):
            log.log(.notice, words.event, .number("pending", count), success, .code(code))
        case (let count?, nil):
            log.log(.notice, words.event, .number("pending", count), success)
        case (nil, let code?):
            log.log(.notice, words.event, success, .code(code))
        case (nil, nil):
            log.log(.notice, words.event, success)
        }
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
