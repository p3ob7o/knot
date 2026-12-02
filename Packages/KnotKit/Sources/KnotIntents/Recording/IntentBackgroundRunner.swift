#if os(iOS) || os(macOS)
    import AppIntents
    import Foundation
    import KnotCore
    import Synchronization

    /// A grant scoped to the calling intent's perform flow.
    struct IntentBackgroundRunner<I: LongRunningIntent & CancellableIntent>: BackgroundRunner {
        let intent: I
        var name: String { "intent" }

        func run(_ work: BackgroundWork) async throws(KnotError) {
            try await Self.run(work, progress: intent.progress) { operation, onCancel in
                try await intent.performBackgroundTask(operation: operation, onCancel: onCancel)
            }
        }

        static func run(
            _ work: BackgroundWork, progress: Progress,
            grant: (
                _ operation: @escaping @Sendable () async throws -> Void,
                _ onCancel: @escaping @Sendable (IntentCancellationReason) -> Void
            ) async throws -> Void
        ) async throws(KnotError) {
            progress.totalUnitCount = 100
            progress.completedUnitCount = 0
            progress.localizedDescription = String(localized: "Processing recording", bundle: .module)
            let grantState = Mutex(GrantState())
            let grantResult: Result<Void, any Error>
            do {
                try await withTaskCancellationHandler {
                    try await grant(
                        {
                            let task = grantState.withLock { state -> Task<Void, any Error>? in
                                guard !state.closed, state.cancellation == nil, state.task == nil else { return nil }
                                let task = Task {
                                    guard !Task.isCancelled else { throw KnotError.cancelled }
                                    try await work.body { update in
                                        if update.fraction.isFinite {
                                            progress.completedUnitCount = min(
                                                99, Int64(max(0, min(1, update.fraction)) * 100))
                                        }
                                        switch update.step {
                                        case .transcribe:
                                            progress.localizedDescription = String(
                                                localized: "Transcribing", bundle: .module)
                                        case .clean:
                                            progress.localizedDescription = String(
                                                localized: "Cleaning up", bundle: .module)
                                        default:
                                            progress.localizedDescription = String(
                                                localized: "Processing recording", bundle: .module)
                                        }
                                    }
                                }
                                state.task = task
                                return task
                            }
                            guard let task else { throw KnotError.cancelled }
                            try await withTaskCancellationHandler {
                                try await task.value
                            } onCancel: {
                                task.cancel()
                            }
                        },
                        { reason in
                            let task = grantState.withLock { state in
                                state.recordCancellation(reason == .timeout ? .noBackgroundTime : .cancelled)
                            }
                            task?.cancel()
                        })
                } onCancel: {
                    let task = grantState.withLock { state in state.recordCancellation(.cancelled) }
                    task?.cancel()
                }
                grantResult = .success(())
            } catch {
                grantResult = .failure(error)
            }

            // Close registration before joining so a delayed operation cannot escape the grant.
            let task = grantState.withLock { state in
                state.closed = true
                return state.task
            }
            task?.cancel()
            let workResult = await task?.result
            if let cancellation = grantState.withLock({ $0.cancellation }) { throw cancellation }
            do {
                try grantResult.get()
                try workResult?.get()
            } catch let failure as KnotError {
                throw failure
            } catch is CancellationError {
                throw KnotError.cancelled
            } catch {
                throw KnotError.noBackgroundTime
            }
            progress.completedUnitCount = 100
        }

        private struct GrantState {
            var closed = false
            var task: Task<Void, any Error>?
            var cancellation: KnotError?

            mutating func recordCancellation(_ reason: KnotError) -> Task<Void, any Error>? {
                if cancellation == nil || reason == .noBackgroundTime { cancellation = reason }
                return task
            }
        }
    }
#endif
