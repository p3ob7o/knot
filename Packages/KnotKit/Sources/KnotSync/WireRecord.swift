import Foundation
import KnotCore
import KnotStore

enum WireZone: String, Codable, Sendable {
    case stream = "Stream"
    case attachments = "Attachments"
}

enum WireKind: String, Sendable {
    case note = "Note"
    case segment = "Segment"
    case setting = "Setting"
    case zoneIdentity = "ZoneIdentity"
    case asset = "Asset"

    var zone: WireZone { self == .asset ? .attachments : .stream }
}

/// A reference includes its action even for fields this build does not understand.
struct WireReference: Hashable, Codable, Sendable {
    let name: String
    let zone: String
    let action: Int64

    static func note(_ id: NoteID) -> Self {
        Self(name: id.description, zone: WireZone.stream.rawValue, action: 0)
    }
}

/// An asset handle belongs to the transport. Its file bytes are outside the record budget.
indirect enum WireField: Hashable, Codable, Sendable {
    case string(String)
    case encryptedString(String)
    case int(Int64)
    case double(Double)
    case date(Date)
    case reference(WireReference)
    case asset(UUID)
    case data(Data)
    case location(latitude: Double, longitude: Double)
    case list([WireField])
    case opaque(Data)

    var payloadBytes: Int {
        switch self {
        case .string(let value), .encryptedString(let value): value.utf8.count
        case .int, .double, .date: 8
        case .reference(let value): value.name.utf8.count + value.zone.utf8.count + 8
        case .location: 16
        case .data(let value), .opaque(let value): value.count
        case .asset: 16
        case .list(let values): values.reduce(0) { $0 + $1.payloadBytes }
        }
    }
}

struct WireAddress: Hashable, Codable, Sendable {
    let zone: WireZone
    let kind: String
    let name: String

    init(zone: WireZone, kind: String, name: String) {
        self.zone = zone
        self.kind = kind
        self.name = name
    }

    init(_ kind: WireKind, _ name: String) {
        self.init(zone: kind.zone, kind: kind.rawValue, name: name)
    }

    init(_ key: SyncRecordKey) {
        switch key.kind {
        case .note: self.init(.note, key.id)
        case .segment: self.init(.segment, key.id)
        case .setting: self.init(.setting, key.id)
        case .asset: self.init(.asset, key.id)
        }
    }

    var storeKey: SyncRecordKey? {
        switch (zone, WireKind(rawValue: kind)) {
        case (.stream, .note): NoteID(name).map { SyncRecordKey(.note, $0.description) }
        case (.stream, .segment): SegmentID(name).map { SyncRecordKey(.segment, $0.description) }
        case (.stream, .setting) where WireRecord.syncedSetting(name) != nil: SyncRecordKey(.setting, name)
        case (.attachments, .asset): AssetID(name).map { SyncRecordKey(.asset, $0.description) }
        default: nil
        }
    }

    var opaqueKey: SyncOpaqueKey {
        SyncOpaqueKey(zoneName: zone.rawValue, recordType: kind, recordID: name)
    }
}

struct WireRecord: Hashable, Sendable {
    static let recordLimit = 1_048_576
    static let zoneIdentityName = "zone-identity"

    let address: WireAddress
    var fields: [String: WireField]
    var systemFields: Data? = nil

    var fieldBytes: Int { fields.values.reduce(0) { $0 + $1.payloadBytes } }

    var recordBytes: Int {
        fieldBytes + fields.keys.reduce(0) { $0 + $1.utf8.count }
            + address.kind.utf8.count + address.name.utf8.count + address.zone.rawValue.utf8.count
    }

    static func syncedSetting(_ name: String) -> SettingKey? {
        switch name {
        case "append_window", "cleanup_enabled", "english_variant": SettingKey(rawValue: name)
        default: nil
        }
    }

    static func identity(_ id: UUID) -> Self {
        Self(address: WireAddress(.zoneIdentity, zoneIdentityName), fields: ["identity": .string(id.uuidString)])
    }

    func streamIdentity() throws(KnotError) -> UUID {
        guard address == WireAddress(.zoneIdentity, Self.zoneIdentityName),
            case .string(let value) = fields["identity"], let id = UUID(uuidString: value)
        else { throw .syncFinal }
        return id
    }

    /// Known records keep unowned fields in the store. Unknown kinds have no local
    /// projection and can be round-tripped as the original wire record.
    enum Mapping {
        case value(SyncFetchedRecord)
        case identity(UUID, original: WireRecord)
        case opaque(WireRecord)
    }

    func decode(serverDate: Date) throws(KnotError) -> Mapping {
        if address.kind == WireKind.zoneIdentity.rawValue, address.zone == .stream {
            return .identity(try streamIdentity(), original: self)
        }
        guard let key = address.storeKey else { return .opaque(self) }
        guard recordBytes <= Self.recordLimit, let systemFields else { throw .syncFinal }
        var reader = WireReader(fields: fields)
        let value: SyncValue
        switch key.kind {
        case .note:
            guard let id = NoteID(key.id) else { throw .syncFinal }
            var note = Note(
                id: id, createdAt: try reader.required(reader.date("createdAt")),
                closedAt: try reader.date("closedAt"), deletedAt: try reader.date("deletedAt"))
            let title = try reader.string("title", encrypted: true)
            let origin = try reader.required(reader.string("titleOrigin"))
            let edited = try reader.date("titleEditedAt")
            if title != nil || origin != TitleOrigin.none.rawValue || edited != nil {
                try note.setTitle(title, origin: TitleOrigin(rawValue: origin), at: edited ?? note.createdAt)
            }
            value = .note(note)
        case .segment:
            value = try reader.segment(key.id)
        case .setting:
            guard let setting = Self.syncedSetting(key.id) else { return .opaque(self) }
            value = .setting(setting, value: try reader.required(reader.string("value")))
        case .asset:
            guard let id = AssetID(key.id), let segment = try reader.id("segmentID", SegmentID.init) else {
                throw .syncFinal
            }
            let size = try reader.required(reader.int("byteCount"))
            guard size >= 0 else { throw .syncFinal }
            value = .asset(
                Asset(
                    id: id, segmentID: segment, kind: AssetKind(rawValue: try reader.required(reader.string("kind"))),
                    byteCount: size, sha256: try reader.required(reader.string("sha256")),
                    availability: .remote, upload: .published))
        // Keep the transport's file handle when mapping a whole asset record.
        }
        return .value(
            SyncFetchedRecord(
                value: value, systemFields: systemFields,
                opaqueFields: reader.fields.isEmpty ? nil : try Self.archive(reader.fields),
                serverDate: serverDate))
    }

    func fetchedOpaqueRecord(serverDate: Date) throws(KnotError) -> SyncFetchedOpaqueRecord {
        guard let systemFields else { throw .syncFinal }
        return SyncFetchedOpaqueRecord(
            key: address.opaqueKey, payload: try Self.archive(fields), systemFields: systemFields,
            serverDate: serverDate)
    }

    init(opaque record: SyncOpaqueRecord) throws(KnotError) {
        guard let zone = WireZone(rawValue: record.key.zoneName) else { throw .syncFinal }
        self.init(
            address: WireAddress(zone: zone, kind: record.key.recordType, name: record.key.recordID),
            fields: try Self.unarchive(record.payload), systemFields: record.systemFields)
    }

    init(address: WireAddress, fields: [String: WireField], systemFields: Data? = nil) {
        self.address = address
        self.fields = fields
        self.systemFields = systemFields
    }

    init(_ value: SyncValue, systemFields: Data? = nil, opaqueFields: Data? = nil) throws(KnotError) {
        var fields: [String: WireField] = if let opaqueFields { try Self.unarchive(opaqueFields) } else { [:] }
        switch value {
        case .note(let note):
            fields["title"] = note.title.map(WireField.encryptedString)
            fields["titleOrigin"] = .string(note.titleOrigin.rawValue)
            fields["createdAt"] = .date(note.createdAt)
            fields["titleEditedAt"] = note.titleEditedAt.map(WireField.date)
            fields["closedAt"] = note.closedAt.map(WireField.date)
            fields["deletedAt"] = note.deletedAt.map(WireField.date)
        case .segment(let segment, let upload):
            try fields.write(segment, upload: upload)
        case .setting(let key, let stored):
            guard Self.syncedSetting(key.rawValue) != nil else { throw .syncFinal }
            fields["value"] = .string(stored)
        case .asset(let asset):
            fields["segmentID"] = .string(asset.segmentID.description)
            fields["kind"] = .string(asset.kind.rawValue)
            fields["sha256"] = .string(asset.sha256)
            fields["byteCount"] = .int(asset.byteCount)
        }
        self.init(address: WireAddress(value.key), fields: fields, systemFields: systemFields)
    }

    private static func archive(_ fields: [String: WireField]) throws(KnotError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        do {
            return try encoder.encode(fields)
        } catch {
            throw .syncFinal
        }
    }

    private static func unarchive(_ payload: Data) throws(KnotError) -> [String: WireField] {
        do {
            return try JSONDecoder().decode([String: WireField].self, from: payload)
        } catch {
            throw .syncFinal
        }
    }
}

/// Reading consumes known fields so that the remainder can be written back unchanged.
struct WireReader {
    var fields: [String: WireField]

    func required<T>(_ value: T?) throws(KnotError) -> T {
        guard let value else { throw .syncFinal }
        return value
    }

    mutating func string(_ key: String, encrypted: Bool = false) throws(KnotError) -> String? {
        guard let field = fields.removeValue(forKey: key) else { return nil }
        switch (field, encrypted) {
        case (.string(let value), false), (.encryptedString(let value), true): return value
        default: throw .syncFinal
        }
    }

    mutating func int(_ key: String) throws(KnotError) -> Int64? {
        guard let field = fields.removeValue(forKey: key) else { return nil }
        guard case .int(let value) = field else { throw .syncFinal }
        return value
    }

    mutating func date(_ key: String) throws(KnotError) -> Date? {
        guard let field = fields.removeValue(forKey: key) else { return nil }
        guard case .date(let value) = field, value.timeIntervalSinceReferenceDate.isFinite else { throw .syncFinal }
        return value
    }

    mutating func id<T>(_ key: String, _ parse: (String) -> T?) throws(KnotError) -> T? {
        guard let raw = try string(key) else { return nil }
        guard let value = parse(raw) else { throw .syncFinal }
        return value
    }
}
