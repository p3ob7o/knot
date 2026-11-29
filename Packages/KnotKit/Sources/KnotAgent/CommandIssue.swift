import KnotCore

/// The fields the CLI renders for a KnotError or an incomplete export report.
struct CommandIssue {
    let code: ErrorCode
    let message: String
    let errorClass: ErrorClass
    let next: NextAction
    let retry: RetryAdvice
    let written: WriteOutcome
    let exitStatus: ExitStatus
    let context: ErrorContext
}

extension CommandIssue {
    init(_ error: KnotError) {
        // CLI captures go straight to the store. The app's Inbox fallback is unavailable here.
        let written: WriteOutcome =
            error.code == KnotError.storeNotOpen.code && error.written == .keptInInbox ? .nothing : error.written
        let message =
            if error.code == KnotError.storeNotOpen.code, written == .nothing {
                "The store is not open yet, is migrating, or did not answer in time."
            } else {
                ErrorSentences.meaning[error.code] ?? "An error that this build does not describe."
            }
        self.init(
            code: error.code, message: message, errorClass: error.errorClass, next: error.next,
            retry: error.retry, written: written, exitStatus: error.exitStatus, context: error.context)
    }
}
