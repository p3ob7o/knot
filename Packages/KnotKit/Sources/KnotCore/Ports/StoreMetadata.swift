import Foundation

/// Store information that the command line can read even while the app is closed.
public struct StoreMetadata: Hashable, Sendable {
    public var schemaVersion: Int
    public var deviceID: DeviceID
    public var lastSyncedAt: Date?

    public init(schemaVersion: Int, deviceID: DeviceID, lastSyncedAt: Date? = nil) {
        self.schemaVersion = schemaVersion
        self.deviceID = deviceID
        self.lastSyncedAt = lastSyncedAt
    }
}
