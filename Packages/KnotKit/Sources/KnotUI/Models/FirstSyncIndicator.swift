import KnotCore

/// Shows the Notes placeholder during the first fetch of a launch on a device that has yet to sync.
public struct FirstSyncIndicator {
    public private(set) var status: SyncStatus = .off
    private var canShowFirstFetch = true

    public init() {}

    public mutating func update(_ status: SyncStatus) {
        if case .idle(lastSuccess: .some) = status {
            canShowFirstFetch = false
        } else if self.status == .fetching, status != .fetching {
            canShowFirstFetch = false
        }
        self.status = status
    }

    public func isVisible(hasRows: Bool) -> Bool {
        !hasRows && canShowFirstFetch && status == .fetching
    }
}
