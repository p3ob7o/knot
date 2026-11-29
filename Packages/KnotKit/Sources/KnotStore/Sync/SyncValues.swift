import CryptoKit
import Foundation
import KnotCore

public enum SyncEnvironment: String, Sendable {
    case development, production
}

/// A callback must present the exact generations issued by this store.
public struct SyncGeneration: Hashable, Sendable {
    public let run: Int64
    public let account: Int64
}

public enum SyncRecordKind: String, Codable, CaseIterable, Sendable {
    case note, segment, setting, asset
}

public struct SyncRecordKey: Hashable, Codable, Sendable {
    public let kind: SyncRecordKind
    public let id: String

    public init(_ kind: SyncRecordKind, _ id: String) {
        self.kind = kind
        self.id = id
    }
}

/// CloudKit-independent values. The adapter converts these to wire fields and keeps any
/// unrecognized fields in the opaque payload. Local revisions and arrival marks are omitted.
public enum SyncValue: Hashable, Codable, Sendable {
    case note(Note)
    case segment(Segment, assetUpload: AssetUpload?)
    case setting(SettingKey, value: String)
    case asset(Asset)

    public var key: SyncRecordKey {
        switch self {
        case .note(let note): SyncRecordKey(.note, note.id.description)
        case .segment(let segment, _): SyncRecordKey(.segment, segment.id.description)
        case .setting(let key, _): SyncRecordKey(.setting, key.rawValue)
        case .asset(let asset): SyncRecordKey(.asset, asset.id.description)
        }
    }

    var deletedAt: Date? {
        switch self {
        case .note(let note): note.deletedAt
        case .segment(let segment, _): segment.deletedAt
        case .asset, .setting: nil
        }
    }

    var wireValue: Self {
        switch self {
        case .note(var note):
            note.revision = 0
            note.updatedAt = note.createdAt
            note.lastCaptureEndedAt = note.createdAt
            return .note(note)
        case .segment(var segment, let upload):
            segment.revision = 0
            segment.arrivedAt = nil
            return .segment(segment, assetUpload: upload)
        case .asset(var asset):
            asset.availability = .remote
            asset.upload = .published
            return .asset(asset)
        case .setting: return self
        }
    }

    func digest() throws -> Data {
        Data(SHA256.hash(data: try SyncCoding.encode(wireValue)))
    }

    var textDigest: Data? {
        guard case .segment(let segment, _) = self else { return nil }
        return Data(SHA256.hash(data: Data(segment.text.utf8)))
    }
}

public struct SyncFetchedRecord: Codable, Sendable {
    public let value: SyncValue
    public let systemFields: Data
    public let opaqueFields: Data?
    public let serverDate: Date

    public init(value: SyncValue, systemFields: Data, opaqueFields: Data? = nil, serverDate: Date) {
        self.value = value
        self.systemFields = systemFields
        self.opaqueFields = opaqueFields
        self.serverDate = serverDate
    }
}

public struct SyncRemoteDeletion: Sendable {
    public let key: SyncRecordKey
    public let serverDate: Date

    public init(key: SyncRecordKey, serverDate: Date) {
        self.key = key
        self.serverDate = serverDate
    }
}

public struct SyncPendingRecord: Sendable {
    public let key: SyncRecordKey
    /// No value means a hard deletion. Soft deletes have a value with a deletion date.
    public let value: SyncValue?
    public let systemFields: Data?
    public let opaqueFields: Data?
    public let version: Int64
    public let ticket: UUID
}

public enum SyncBatchDecision: Sendable {
    case include(fieldBytes: Int)
    case skip
    case recordTooLarge
}

public enum SyncSentOutcome: Sendable {
    case saved(systemFields: Data, serverDate: Date)
    case deleted(serverDate: Date)
    case retry
    /// A save with archived system fields was refused because the item is missing.
    /// Check needsInventory before starting the next send.
    case unknownItem
    case recordTooLarge
}

public struct SyncSentRecord: Sendable {
    public let record: SyncPendingRecord
    public let outcome: SyncSentOutcome

    public init(_ record: SyncPendingRecord, outcome: SyncSentOutcome) {
        self.record = record
        self.outcome = outcome
    }
}

public struct SyncDiagnostics: Hashable, Sendable {
    public let pending: Int
    public let synced: Int
    public let lastSyncAt: Date?
    public let recordTooLarge: Int
}

enum SyncCoding {
    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
