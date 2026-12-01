import KnotCore

#if os(iOS)
    import UIKit
#endif

/// Runs one drain in the app's short UIKit background grant.
public struct UIKitBackgroundRunner: BackgroundRunner {
    /// Returns the grant's end operation, or nil if UIKit refused the grant.
    typealias Begin = @MainActor (@escaping @MainActor () -> Void) -> (@MainActor () -> Void)?

    public let name = "background_task"
    private let begin: Begin
    private let log: KnotLog

    init(begin: @escaping Begin, log: KnotLog = KnotLog(.capture)) {
        self.begin = begin
        self.log = log
    }

    #if os(iOS)
        @available(iOSApplicationExtension, unavailable)
        public init(log: KnotLog = KnotLog(.capture)) {
            self.init(
                begin: { expire in
                    let application = UIApplication.shared
                    let identifier = application.beginBackgroundTask(
                        withName: "background_task", expirationHandler: expire)
                    guard identifier != .invalid else { return nil }
                    return { application.endBackgroundTask(identifier) }
                }, log: log)
        }
    #endif

    @MainActor
    public func run(_ work: BackgroundWork) async throws(KnotError) {
        if Task.isCancelled { throw KnotError.cancelled }
        if let capture = work.captureID {
            log.capture(capture, "background_task")
        } else {
            log.log(.info, "background_task")
        }

        let grant = Grant()
        guard let end = begin({ [weak grant] in grant?.expire() }) else {
            throw KnotError.noBackgroundTime
        }
        grant.end = end
        defer { grant.finish() }
        // The expiration callback can arrive before begin returns.
        if grant.expired { throw KnotError.noBackgroundTime }
        if Task.isCancelled { throw KnotError.cancelled }

        let task = Task { () -> Result<Void, KnotError> in
            if Task.isCancelled { return .failure(.cancelled) }
            do throws(KnotError) {
                try await work.body { _ in }
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        grant.task = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if grant.expired { throw KnotError.noBackgroundTime }
        if Task.isCancelled { throw KnotError.cancelled }
        try result.get()
    }

    /// UIKit calls expiration on the main actor. End the grant there before returning,
    /// even when the cancelled work still needs to unwind.
    @MainActor
    private final class Grant {
        var task: Task<Result<Void, KnotError>, Never>?
        var end: (@MainActor () -> Void)?
        private(set) var expired = false

        func expire() {
            expired = true
            task?.cancel()
            finish()
        }

        func finish() {
            let end = self.end
            self.end = nil
            end?()
        }
    }
}
