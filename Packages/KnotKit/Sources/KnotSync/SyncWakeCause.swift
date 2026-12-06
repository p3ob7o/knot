import KnotCore

enum SyncWakeCause: Equatable, Sendable {
    case runStart
    case storeChange(counter: Int64)
    case settingsChange
    case accountNotification
    case appForeground
    case retryTimer
    case questionAnswer
    case accountPause
    case scheduledZoneLoss
    case recordsWithoutReceiver
    case scheduledFetchReplay

    func log(to log: KnotLog, passRunning: Bool) {
        let running = LogField.flag("pass_running", passRunning)
        let event: StaticString
        switch self {
        case .runStart: event = "sync_wake cause=run_start"
        case .storeChange(let counter):
            log.log(.notice, "sync_wake cause=store_change", running, .number("store_counter", Int(counter)))
            return
        case .settingsChange: event = "sync_wake cause=settings_change"
        case .accountNotification: event = "sync_wake cause=account_notification"
        case .appForeground: event = "sync_wake cause=app_foreground"
        case .retryTimer: event = "sync_wake cause=retry_timer"
        case .questionAnswer: event = "sync_wake cause=question_answer"
        case .accountPause: event = "sync_wake cause=account_pause"
        case .scheduledZoneLoss: event = "sync_wake cause=scheduled_zone_loss"
        case .recordsWithoutReceiver: event = "sync_wake cause=records_without_receiver"
        case .scheduledFetchReplay: event = "sync_wake cause=scheduled_fetch_replay"
        }
        log.log(.notice, event, running)
    }
}
