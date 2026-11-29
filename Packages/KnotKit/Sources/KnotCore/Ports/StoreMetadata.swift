import Foundation

/// Store information that the command line can read even while the app is closed.
public struct StoreMetadata: Hashable, Sendable {
    public var schemaVersion: Int
    public var deviceID: DeviceID
    public var lastSyncedAt: Date?
    /// Speech readiness observed by the app, or nil until it has made an observation.
    public var speechReadiness: TranscriberReadiness?

    public init(
        schemaVersion: Int, deviceID: DeviceID, lastSyncedAt: Date? = nil,
        speechReadiness: TranscriberReadiness? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.deviceID = deviceID
        self.lastSyncedAt = lastSyncedAt
        self.speechReadiness = speechReadiness
    }
}
