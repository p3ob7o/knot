import Foundation
import GRDB
import KnotCore

/// The adapter supplies the wire identity and archives. The store never decodes the payload.
public struct SyncOpaqueKey: Codable, Hashable, Sendable {
    public let zoneName: String
    public let recordType: String
    public let recordID: String

    public init(zoneName: String, recordType: String, recordID: String) {
        self.zoneName = zoneName
        self.recordType = recordType
        self.recordID = recordID
    }

    fileprivate var arguments: StatementArguments { [zoneName, recordType, recordID] }

    fileprivate func encodedID() throws -> String { try SyncCoding.encode(self).base64EncodedString() }
}

public struct SyncFetchedOpaqueRecord: Sendable {
    public let key: SyncOpaqueKey
    public let payload: Data
    public let systemFields: Data
    public let serverDate: Date

    public init(key: SyncOpaqueKey, payload: Data, systemFields: Data, serverDate: Date) {
        self.key = key
        self.payload = payload
        self.systemFields = systemFields
        self.serverDate = serverDate
    }
}

public struct SyncOpaqueDeletion: Sendable {
    public let key: SyncOpaqueKey
    public let serverDate: Date

    public init(key: SyncOpaqueKey, serverDate: Date) {
        self.key = key
        self.serverDate = serverDate
    }
}

public struct SyncOpaqueRecord: Sendable {
    public let key: SyncOpaqueKey
    public let payload: Data
    public let systemFields: Data?
    public let pendingVersion: Int64?
    fileprivate let queueID: String

    fileprivate init(_ row: Row, privacy: SyncPrivacy) throws {
        key = SyncOpaqueKey(zoneName: row["zone_name"], recordType: row["record_type"], recordID: row["record_id"])
        payload = try privacy.openPayload(row["payload"])
        systemFields = try privacy.open(row["system_fields"])
        pendingVersion = row["pending_version"]
        queueID = row["queue_id"]
    }
}

extension SyncRepository {
    public func opaqueRecord(
        _ key: SyncOpaqueKey, generation: SyncGeneration
    ) async throws(KnotError) -> SyncOpaqueRecord? {
        try await read { control in
            _ = try control.checked(generation)
            guard control.question == nil, let zone = try control.activeZone() else { throw KnotError.cancelled }
            let row = try Row.fetchOne(
                control.db,
                sql: """
                    SELECT r.*, c.version AS pending_version FROM sync_opaque_record AS r
                    LEFT JOIN change_log AS c ON c.record_type = 'opaque' AND c.record_id = r.queue_id
                    WHERE r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                        AND r.zone_name = ? AND r.record_type = ? AND r.record_id = ?
                    """, arguments: zone + key.arguments)
            return try row.map { try SyncOpaqueRecord($0, privacy: notes.database.syncPrivacy) }
        }
    }

    /// Page by the last key returned within a send. Skip isolated versions until they change.
    public func pendingOpaqueRecords(
        send: UUID, generation: SyncGeneration, after: SyncOpaqueKey? = nil, limit: Int = 250
    ) async throws(KnotError) -> [SyncOpaqueRecord] {
        try await read { control in
            _ = try control.checked(generation)
            guard control.sendID == send.uuidString else { throw KnotError.cancelled }
            guard control.question == nil, control.fetchReady, let zone = try control.activeZone(), limit > 0 else {
                return []
            }
            let cursor = after == nil ? "" : "AND (r.zone_name, r.record_type, r.record_id) > (?, ?, ?)"
            let rows = try Row.fetchAll(
                control.db,
                sql: """
                    SELECT r.*, c.version AS pending_version FROM sync_opaque_record AS r
                    JOIN change_log AS c ON c.record_type = 'opaque' AND c.record_id = r.queue_id
                    LEFT JOIN sync_record AS s ON s.account_digest = r.account_digest
                        AND s.environment = r.environment AND s.zone_identity = r.zone_identity
                        AND s.record_type = 'opaque' AND s.record_id = r.queue_id
                    WHERE r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                        AND c.version IS NOT s.oversize_version \(cursor)
                    ORDER BY r.zone_name, r.record_type, r.record_id LIMIT ?
                    """, arguments: zone + (after?.arguments ?? []) + [min(limit, 250)])
            return try rows.map { try SyncOpaqueRecord($0, privacy: notes.database.syncPrivacy) }
        }
    }

    public func hasOversizeOpaqueRecords() async throws(KnotError) -> Bool {
        try await read { control in
            guard let zone = try control.activeZone() else { return false }
            return try Bool.fetchOne(
                control.db,
                sql: """
                    SELECT EXISTS (
                        SELECT 1 FROM sync_record AS r JOIN change_log AS c
                            ON c.record_type = r.record_type AND c.record_id = r.record_id
                        WHERE r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                            AND r.record_type = 'opaque' AND c.version = r.oversize_version)
                    """, arguments: zone) ?? false
        }
    }

    public func isolateOversizeOpaque(
        _ record: SyncOpaqueRecord, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard let zone = try control.activeZone(), let version = record.pendingVersion else { return }
            try tx.db.execute(
                sql: """
                    INSERT INTO sync_record (account_digest, environment, zone_identity, record_type, record_id, oversize_version)
                    SELECT ?, ?, ?, 'opaque', ?, ?
                    WHERE EXISTS (SELECT 1 FROM change_log WHERE record_type = 'opaque' AND record_id = ? AND version = ?)
                    ON CONFLICT (account_digest, environment, zone_identity, record_type, record_id)
                    DO UPDATE SET oversize_version = excluded.oversize_version
                    """, arguments: zone + [record.queueID, version, record.queueID, version])
        }
    }

    public func acknowledgeOpaqueSave(
        _ record: SyncOpaqueRecord, systemFields: Data, serverDate: Date, send: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.sendID == send.uuidString, control.question == nil,
                let zone = try control.activeZone(), let partition = control.partition
            else { throw KnotError.cancelled }
            guard let version = record.pendingVersion else { return }
            let key = zone + record.key.arguments
            guard try tx.acceptsOpaqueSave(key: key, at: serverDate.stored) else { return }
            try tx.db.execute(
                sql: """
                    UPDATE sync_opaque_record SET system_fields = ?, server_date = ?
                    WHERE \(StoreTransaction.opaqueKeyPredicate) AND EXISTS (
                        SELECT 1 FROM change_log AS c WHERE c.record_type = 'opaque'
                            AND c.record_id = sync_opaque_record.queue_id AND c.version = ?)
                    """,
                arguments: [try tx.store.syncPrivacy.seal(systemFields), serverDate.stored]
                    + key + [version])
            guard tx.db.changesCount != 0 else { return }
            try tx.dequeueOpaque(record.queueID)
            try tx.clearOpaqueTombstone(key: key)
            try tx.observeServerDate(serverDate, partition: partition)
        }
    }
}

extension StoreTransaction {
    static let opaqueZonePredicate = "account_digest = ? AND environment = ? AND zone_identity = ?"
    static let opaqueKeyPredicate = opaqueZonePredicate + " AND zone_name = ? AND record_type = ? AND record_id = ?"

    func storeOpaque(_ record: SyncFetchedOpaqueRecord, zone: StatementArguments, seen: String?) throws {
        let key = zone + record.key.arguments
        guard try acceptsOpaqueSave(key: key, at: record.serverDate.stored) else { return }
        let queueID = try record.key.encodedID()
        try db.execute(
            sql: """
                INSERT INTO sync_opaque_record (account_digest, environment, zone_identity, zone_name, record_type,
                    record_id, payload, system_fields, server_date, queue_id, seen_fetch)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (account_digest, environment, zone_identity, zone_name, record_type, record_id)
                DO UPDATE SET payload = excluded.payload, system_fields = excluded.system_fields,
                    server_date = excluded.server_date, seen_fetch = excluded.seen_fetch
                WHERE sync_opaque_record.server_date IS NULL OR sync_opaque_record.server_date < excluded.server_date
                    OR (sync_opaque_record.server_date = excluded.server_date
                        AND sync_opaque_record.system_fields IS NOT NULL)
                """,
            arguments: key + [
                try store.syncPrivacy.sealPayload(record.payload), try store.syncPrivacy.seal(record.systemFields),
                record.serverDate.stored, queueID, seen,
            ])
        // An older replay still proves the record exists in this inventory.
        if db.changesCount != 0 {
            try dequeueOpaque(queueID)
            try clearOpaqueTombstone(key: key)
        } else if let seen {
            try db.execute(
                sql: "UPDATE sync_opaque_record SET seen_fetch = ? WHERE \(Self.opaqueKeyPredicate)",
                arguments: [seen] + key)
        }
    }

    func acceptsOpaqueSave(key: StatementArguments, at date: Double) throws -> Bool {
        let deleted = try Double.fetchOne(
            db, sql: "SELECT deleted_at FROM sync_opaque_tombstone WHERE \(Self.opaqueKeyPredicate)", arguments: key)
        return deleted.map { date > $0 } ?? true
    }

    func clearOpaqueTombstone(key: StatementArguments) throws {
        try db.execute(
            sql: "DELETE FROM sync_opaque_tombstone WHERE \(Self.opaqueKeyPredicate)", arguments: key)
    }

    func dequeueOpaque(_ queueID: String) throws {
        try db.execute(
            sql: "DELETE FROM change_log WHERE record_type = 'opaque' AND record_id = ?", arguments: [queueID])
    }

    /// A single authorized destination owns the retained payloads. Moving them avoids
    /// resurrecting a deleted field or record when a device returns to an earlier destination.
    func requeueOpaquePayloads(in zone: StatementArguments, includeCurrent: Bool) throws {
        try rehomeKnownOpaqueFields(in: zone)
        let filter =
            includeCurrent ? "" : "AND NOT (r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?)"
        let arguments: StatementArguments = includeCurrent ? [] : zone
        try db.execute(sql: "UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1")
        try db.execute(
            sql: """
                INSERT INTO change_log (record_type, record_id, version)
                SELECT 'opaque', queue_id, next_version FROM sync_opaque_record AS r CROSS JOIN sync_control
                WHERE singleton = 1 \(filter)
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version
                """, arguments: arguments)
        try db.execute(
            sql: """
                UPDATE sync_opaque_record SET account_digest = ?, environment = ?, zone_identity = ?,
                    system_fields = NULL, server_date = NULL, seen_fetch = NULL
                WHERE NOT (\(Self.opaqueZonePredicate))
                """, arguments: zone + zone)
    }

    private func rehomeKnownOpaqueFields(in zone: StatementArguments) throws {
        let knownFields = """
            (opaque_fields IS NOT NULL OR opaque_fields_floor IS NOT NULL)
                AND record_type IN ('note', 'segment', 'setting')
            """
        let sources = try Row.fetchAll(
            db,
            sql: """
                SELECT account_digest, environment, zone_identity, record_type, record_id, opaque_fields,
                    COALESCE(opaque_fields_floor, server_modified_at) AS fields_date,
                    (\(Self.opaqueZonePredicate)) AS is_destination
                FROM sync_record AS r
                WHERE \(knownFields)
                    AND EXISTS (SELECT 1 FROM change_log AS c
                        WHERE c.record_type = r.record_type AND c.record_id = r.record_id)
                    AND CASE record_type
                        WHEN 'note' THEN EXISTS (SELECT 1 FROM note WHERE id = r.record_id AND sendable = 1)
                        WHEN 'segment' THEN EXISTS (SELECT 1 FROM segment WHERE id = r.record_id
                            AND state NOT IN ('typed.draft', 'voice.recording', 'ink.drawing'))
                        WHEN 'setting' THEN EXISTS (SELECT 1 FROM setting WHERE key = r.record_id)
                    END
                ORDER BY remote_deleted, fields_date DESC, is_destination DESC,
                    account_digest, environment, zone_identity
                """, arguments: zone)
        var moved: Set<SyncRecordKey> = []
        for source in sources {
            guard let kind = SyncRecordKind(rawValue: source["record_type"]) else { throw KnotError.storeDamaged }
            let key = SyncRecordKey(kind, source["record_id"])
            let archive: Data? = source["opaque_fields"]
            let fields = try archive.map(store.syncPrivacy.upgradeOpaqueFields)
            guard moved.insert(key).inserted else { continue }
            if source["is_destination"] as Bool { continue }
            let fieldsDate = (source["fields_date"] as Double?) ?? Date.distantPast.stored
            // A destination's live server evidence still applies. A tombstone for a
            // record we are uploading anew supplies no baseline for that upload.
            try db.execute(
                sql: """
                    INSERT INTO sync_record (account_digest, environment, zone_identity, record_type, record_id,
                        opaque_fields, opaque_fields_floor)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (account_digest, environment, zone_identity, record_type, record_id)
                    DO UPDATE SET opaque_fields = excluded.opaque_fields,
                        opaque_fields_floor = MAX(COALESCE(sync_record.server_modified_at, excluded.opaque_fields_floor),
                            excluded.opaque_fields_floor)
                    """, arguments: zone + [kind.rawValue, key.id, fields, fieldsDate])
            // A tombstone still governs a locally trashed record. Only a live upload
            // with no held live evidence starts again without the old tombstone.
            try db.execute(
                sql: """
                    UPDATE sync_record SET system_fields = NULL, synced_digest = NULL, synced_text_digest = NULL,
                        synced_deleted_at = NULL, synced_version = NULL, server_modified_at = NULL,
                        server_deleted_at = NULL, remote_deleted = 0
                    WHERE \(Self.opaqueZonePredicate) AND record_type = ? AND record_id = ?
                        AND remote_deleted = 1 AND held_live_digest IS NULL AND CASE record_type
                            WHEN 'note' THEN EXISTS (SELECT 1 FROM note
                                WHERE id = sync_record.record_id AND deleted_at IS NULL)
                            WHEN 'segment' THEN EXISTS (SELECT 1 FROM segment
                                WHERE id = sync_record.record_id AND deleted_at IS NULL)
                            ELSE 1 END
                    """, arguments: zone + [kind.rawValue, key.id])
        }
        for source in sources where !(source["is_destination"] as Bool) {
            try db.execute(
                sql: """
                    UPDATE sync_record SET opaque_fields = NULL, opaque_fields_floor = NULL
                    WHERE \(Self.opaqueZonePredicate) AND record_type = ? AND record_id = ?
                    """,
                arguments: [
                    source["account_digest"] as String, source["environment"] as String,
                    source["zone_identity"] as String, source["record_type"] as String, source["record_id"] as String,
                ])
        }
    }

    static func rekeyLegacyOpaqueFields(in db: Database, privacy: SyncPrivacy) throws {
        let format = SyncPrivacy.opaqueFieldsFormat
        let legacy = try Row.fetchAll(
            db,
            sql: """
                SELECT account_digest, environment, zone_identity, record_type, record_id, opaque_fields
                FROM sync_record WHERE substr(opaque_fields, 1, ?) != ?
                """, arguments: [format.count, format])
        for row in legacy {
            let fields: Data
            do {
                fields = try privacy.upgradeOpaqueFields(row["opaque_fields"])
            } catch let error as KnotError where error == .storeDamaged {
                // The archives may belong to a different install. Keep their bytes in the copy.
                continue
            }
            try db.execute(
                sql: """
                    UPDATE sync_record SET opaque_fields = ? WHERE \(opaqueZonePredicate)
                        AND record_type = ? AND record_id = ?
                    """,
                arguments: [
                    fields, row["account_digest"] as String, row["environment"] as String,
                    row["zone_identity"] as String, row["record_type"] as String, row["record_id"] as String,
                ])
        }
    }

    static func resetOpaqueArchives(in db: Database) throws {
        try db.execute(
            sql: """
                UPDATE sync_opaque_record SET system_fields = NULL, server_date = NULL, seen_fetch = NULL;
                UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
                INSERT INTO change_log (record_type, record_id, version)
                SELECT 'opaque', queue_id, next_version FROM sync_opaque_record CROSS JOIN sync_control
                WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
                """)
    }

    /// Keep the held deletion date as the replay floor until the retained payload uploads.
    func clearHeldOpaqueArchives(in zone: StatementArguments, fetchID: String) throws {
        try db.execute(
            sql: """
                UPDATE sync_opaque_record AS r
                SET system_fields = NULL, server_date = h.server_date
                FROM sync_held AS h
                WHERE \(Self.opaqueZonePredicate) AND h.fetch_id = ? AND h.record_type = 'opaque'
                    AND h.record_id = r.queue_id AND (r.server_date IS NULL OR h.server_date >= r.server_date)
                """, arguments: zone + [fetchID])
    }
}

extension SyncMerge {
    static let opaqueDeletionKind = "opaque"

    func holdOpaqueDeletion(_ deletion: SyncOpaqueDeletion) throws {
        let id = try deletion.key.encodedID()
        try hold(
            type: Self.opaqueDeletionKind, id: id, at: deletion.serverDate, serverDate: deletion.serverDate, hard: true)
    }

    func applyHeldOpaqueDeletions() throws {
        let held = try Row.fetchAll(
            db,
            sql: "SELECT record_id, server_date FROM sync_held WHERE fetch_id = ? AND record_type = ?",
            arguments: [fetchID, Self.opaqueDeletionKind])
        for row in held {
            guard let key = Data(base64Encoded: row["record_id"] as String) else { throw KnotError.storeDamaged }
            let decoded = try JSONDecoder().decode(SyncOpaqueKey.self, from: key)
            let scope = zone + decoded.arguments
            let date: Double = row["server_date"]
            try db.execute(
                sql: """
                    DELETE FROM sync_opaque_record WHERE \(StoreTransaction.opaqueKeyPredicate)
                        AND system_fields IS NOT NULL AND server_date <= ?
                    """,
                arguments: scope + [date])
            try db.execute(
                sql: """
                    INSERT INTO sync_opaque_tombstone
                    SELECT ?, ?, ?, ?, ?, ?, ?
                    WHERE NOT EXISTS (SELECT 1 FROM sync_opaque_record
                        WHERE \(StoreTransaction.opaqueKeyPredicate) AND server_date IS NOT NULL
                            AND (server_date > ? OR system_fields IS NULL))
                    ON CONFLICT (account_digest, environment, zone_identity, zone_name, record_type, record_id)
                    DO UPDATE SET deleted_at = MAX(deleted_at, excluded.deleted_at)
                    """, arguments: scope + [date] + scope + [date])
        }
    }

    func holdMissingOpaqueRecords(in names: Set<String>, newest: Double?) throws {
        for name in names.sorted() {
            try db.execute(
                sql: """
                    INSERT INTO sync_held (fetch_id, record_type, record_id, deleted_at, server_date, hard)
                    SELECT ?, 'opaque', queue_id, MAX(server_date, COALESCE(?, server_date)),
                        MAX(server_date, COALESCE(?, server_date)), 1
                    FROM sync_opaque_record AS r WHERE \(StoreTransaction.opaqueZonePredicate)
                        AND zone_name = ? AND system_fields IS NOT NULL AND seen_fetch IS NOT ?
                        AND NOT EXISTS (SELECT 1 FROM change_log AS c
                            WHERE c.record_type = 'opaque' AND c.record_id = r.queue_id)
                    ON CONFLICT (fetch_id, record_type, record_id) DO UPDATE SET
                        deleted_at = excluded.deleted_at, server_date = excluded.server_date
                    WHERE sync_held.server_date <
                        (SELECT server_date FROM sync_opaque_record WHERE queue_id = excluded.record_id)
                    """, arguments: [fetchID, newest, newest] + zone + [name, fetchID])
        }
    }
}
