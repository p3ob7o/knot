import KnotCore

/// Shows the Notes placeholder during the first fetch of a launch on a device that has yet to sync.
/// The placeholder can return within that same fetch if the list becomes empty again.
public struct FirstSyncIndicator {
    public private(set) var status: SyncStatus = .off
    private var canShowFirstFetch = true
    private var hasReceivedStatus = false

    public init() {}

    public mutating func update(_ status: SyncStatus) {
        switch status {
        case .idle(lastSuccess: .some), .paused(.recordTooLarge):
            canShowFirstFetch = false
        case .fetching:
            // A subscription that starts mid-fetch has no history for this launch.
            if !hasReceivedStatus { canShowFirstFetch = false }
        default:
            if self.status == .fetching { canShowFirstFetch = false }
        }
        hasReceivedStatus = true
        self.status = status
    }

    public func isVisible(hasRows: Bool) -> Bool {
        !hasRows && canShowFirstFetch && status == .fetching
    }
}
