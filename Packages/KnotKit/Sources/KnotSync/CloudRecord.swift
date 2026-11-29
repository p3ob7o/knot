import CloudKit
import CoreLocation
import Foundation
import KnotCore

extension WireZone {
    var cloudID: CKRecordZone.ID { CKRecordZone.ID(zoneName: rawValue) }
}

extension WireAddress {
    var cloudID: CKRecord.ID { CKRecord.ID(recordName: name, zoneID: zone.cloudID) }

    init?(cloudID: CKRecord.ID, type: String) {
        guard let zone = WireZone(rawValue: cloudID.zoneID.zoneName), cloudID.zoneID == zone.cloudID else {
            return nil
        }
        self.init(zone: zone, kind: type, name: cloudID.recordName)
    }
}

extension WireRecord {
    init(cloud record: CKRecord) throws(KnotError) {
        guard let address = WireAddress(cloudID: record.recordID, type: record.recordType) else {
            throw .syncFinal
        }
        var fields: [String: WireField] = [:]
        for key in record.allKeys() {
            // System-field saves leave omitted keys alone, including future file fields.
            if let value = record[key], value is CKAsset || (value as? [CKAsset])?.isEmpty == false { continue }
            if let encrypted = record.encryptedValues[key] {
                fields[key] = try WireField(cloud: encrypted, encrypted: true)
            } else if let value = record[key], !(address.zone == .attachments && key == "file") {
                fields[key] = try WireField(cloud: value)
            }
        }
        self.init(address: address, fields: fields, systemFields: Self.systemFields(of: record))
    }

    static func systemFields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    func cloudRecord() throws(KnotError) -> CKRecord {
        let record: CKRecord
        if let systemFields {
            do {
                let coder = try NSKeyedUnarchiver(forReadingFrom: systemFields)
                coder.requiresSecureCoding = true
                defer { coder.finishDecoding() }
                guard let restored = CKRecord(coder: coder), restored.recordID == address.cloudID,
                    restored.recordType == address.kind
                else { throw KnotError.syncFinal }
                record = restored
            } catch {
                throw .syncFinal
            }
        } else {
            record = CKRecord(recordType: address.kind, recordID: address.cloudID)
        }

        // System-field archives omit client fields. An owned optional field must also
        // be assigned when it has become nil, so CloudKit clears its previous value.
        for key in optionalPlainFields where fields[key] == nil { record[key] = nil }
        for key in optionalEncryptedFields where fields[key] == nil { record.encryptedValues[key] = nil }

        for (key, value) in fields {
            if value.isEncrypted {
                record.encryptedValues[key] = try value.cloudValue()
            } else {
                record[key] = try value.cloudValue()
            }
        }
        return record
    }

    private var optionalPlainFields: [String] {
        switch WireKind(rawValue: address.kind) {
        case .note: ["closedAt", "deletedAt", "titleEditedAt"]
        case .segment:
            [
                "endedAt", "deletedAt", "processingOwner", "assetID", "assetUpload", "conflictOf", "pieceOf",
                "transcriptionEngine", "transcriptionLocale", "transcriptionOSBuild", "cleanupOSBuild",
                "recognitionEngineVersion", "recognitionLanguage", "recognitionOSBuild", "duration", "recordingEnding",
            ]
        default: []
        }
    }

    private var optionalEncryptedFields: [String] {
        switch WireKind(rawValue: address.kind) {
        case .note: ["title"]
        case .segment: ["rawTranscript"]
        default: []
        }
    }
}

extension WireField {
    private static let encryptedArchivePrefix = Data("Knot.Cloud.EncryptedField\u{0}".utf8)

    fileprivate init(cloud value: Any, encrypted: Bool = false) throws(KnotError) {
        if encrypted {
            if let string = value as? String {
                self = .encryptedString(string)
            } else {
                self = .opaque(Self.encryptedArchivePrefix + (try Self.archive(value)))
            }
            return
        }
        switch value {
        case let string as String: self = .string(string)
        case let number as NSNumber:
            let type = String(cString: number.objCType)
            self = type == "d" || type == "f" ? .double(number.doubleValue) : .int(number.int64Value)
        case let date as Date: self = .date(date)
        case let data as Data: self = .data(data)
        case let location as CLLocation:
            self = .location(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        case let reference as CKRecord.Reference where reference.recordID.zoneID.ownerName == CKCurrentUserDefaultName:
            self = .reference(
                WireReference(
                    name: reference.recordID.recordName, zone: reference.recordID.zoneID.zoneName,
                    action: Int64(reference.action.rawValue)))
        default: self = .opaque(try Self.archive(value))
        }
    }

    private static func archive(_ value: Any) throws(KnotError) -> Data {
        // Future scalar and array field types stay intact through system-field rebuilds.
        // An unknown asset's temporary URL cannot be archived as if it were durable.
        if value is CKAsset || (value as? [CKAsset])?.isEmpty == false { throw .syncFinal }
        do {
            return try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: true)
        } catch {
            throw .syncFinal
        }
    }

    fileprivate var isEncrypted: Bool {
        switch self {
        case .encryptedString: true
        case .opaque(let data): data.starts(with: Self.encryptedArchivePrefix)
        default: false
        }
    }

    fileprivate func cloudValue() throws(KnotError) -> any CKRecordValueProtocol {
        switch self {
        case .string(let value), .encryptedString(let value): return value
        case .int(let value): return NSNumber(value: value)
        case .double(let value): return NSNumber(value: value)
        case .date(let value): return value
        case .data(let value): return value
        case .location(let latitude, let longitude): return CLLocation(latitude: latitude, longitude: longitude)
        case .reference(let value):
            guard let action = CKRecord.ReferenceAction(rawValue: UInt(exactly: value.action) ?? UInt.max) else {
                throw .syncFinal
            }
            let id = CKRecord.ID(recordName: value.name, zoneID: CKRecordZone.ID(zoneName: value.zone))
            return CKRecord.Reference(recordID: id, action: action)
        case .list(let fields):
            var result: [any CKRecordValueProtocol] = []
            for field in fields { result.append(try field.cloudValue()) }
            return result as NSArray
        case .opaque(let data):
            let archive = isEncrypted ? Data(data.dropFirst(Self.encryptedArchivePrefix.count)) : data
            do {
                let classes: [AnyClass] = [
                    NSString.self, NSNumber.self, NSDate.self, NSData.self, NSArray.self,
                    CLLocation.self, CKRecord.Reference.self,
                ]
                guard
                    let value = try NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: archive)
                        as? any CKRecordValueProtocol
                else { throw KnotError.syncFinal }
                return value
            } catch {
                throw .syncFinal
            }
        case .asset: throw .syncFinal
        }
    }
}
