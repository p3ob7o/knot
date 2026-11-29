import Foundation
import GRDB
import KnotCore

extension SyncRepository {
    public func beginSend(generation: SyncGeneration) async throws(KnotError) -> UUID {
        try await write { tx, control in
            _ = try control.checked(generation)
            try control.clearSend()
            let id = UUID()
            try tx.db.execute(
                sql: "UPDATE sync_control SET send_id = ? WHERE singleton = 1", arguments: [id.uuidString])
            return id
        }
    }

    public func endSend(_ send: UUID, generation: SyncGeneration) async throws(KnotError) {
        try await write { _, control in
            _ = try control.checked(generation)
            guard control.sendID == send.uuidString else { throw KnotError.cancelled }
            try control.clearSend()
        }
    }

    public func sendableWorkCount() async throws(KnotError) -> Int {
        try await read { control in
            guard control.question == nil, let zone = try control.activeZone() else { return 0 }
            return try Int.fetchOne(
                control.db,
                sql: """
                    SELECT COUNT(*) FROM change_log AS c
                    WHERE (c.record_type IN ('note', 'segment', 'setting') OR
                        EXISTS (SELECT 1 FROM sync_opaque_record AS o
                            WHERE c.record_type = 'opaque' AND c.record_id = o.queue_id
                                AND o.account_digest = ? AND o.environment = ? AND o.zone_identity = ?))
                    AND NOT EXISTS (SELECT 1 FROM sync_record AS r
                        WHERE r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                            AND r.record_type = c.record_type AND r.record_id = c.record_id
                            AND r.oversize_version = c.version)
                    """, arguments: zone + zone) ?? 0
        }
    }

    /// `select` is a synchronous, side-effect-free builder decision. Pass the fields' byte
    /// count, skip an out-of-scope/unbuildable value, or isolate an oversized record.
    /// By default Attachments is excluded. It is transferred separately from CKSyncEngine.
    public func nextPendingRecords(
        send: UUID, generation: SyncGeneration,
        kinds: Set<SyncRecordKind> = [.note, .segment, .setting], limit: Int = 250, byteBudget: Int = 1_500_000,
        requirePublishedAttachment: Bool = false,
        didIsolate: @Sendable (SyncPendingRecord?) -> Void = { _ in },
        select: @escaping @Sendable (SyncPendingRecord) -> SyncBatchDecision
    ) async throws(KnotError) -> [SyncPendingRecord] {
        let selection: ([SyncPendingRecord], SyncPendingRecord?) = try await write { tx, control in
            _ = try control.checked(generation)
            guard control.sendID == send.uuidString else { throw KnotError.cancelled }
            guard control.question == nil, control.fetchReady, let zone = try control.activeZone(),
                limit > 0, byteBudget > 0, !kinds.isEmpty
            else { return ([], nil) }

            let types = kinds.map(\.rawValue).sorted()
            let placeholders = Array(repeating: "?", count: types.count).joined(separator: ", ")
            var position: StatementArguments = [-1, "", ""]
            var result: [SyncPendingRecord] = []
            var isolated: SyncPendingRecord?
            var bytes = 0
            while result.count < min(limit, 250) {
                let page = try Row.fetchAll(
                    tx.db,
                    sql: """
                        SELECT c.version, c.record_type, c.record_id, r.system_fields, r.opaque_fields, r.remote_deleted
                        FROM change_log AS c INDEXED BY change_log_send_order
                        LEFT JOIN sync_record AS r ON r.account_digest = ? AND r.environment = ?
                            AND r.zone_identity = ? AND r.record_type = c.record_type AND r.record_id = c.record_id
                        WHERE (c.version, c.record_type, c.record_id) > (?, ?, ?)
                            AND c.record_type IN (\(placeholders))
                            AND c.version IS NOT r.oversize_version
                            AND NOT EXISTS (SELECT 1 FROM sync_handed_out AS h WHERE h.send_id = ?
                                AND h.record_type = c.record_type AND h.record_id = c.record_id)
                        ORDER BY c.version, c.record_type, c.record_id LIMIT 250
                        """,
                    arguments: zone + position + StatementArguments(types) + [send.uuidString])
                if page.isEmpty { break }
                for row in page {
                    let version: Int64 = row["version"]
                    let type: String = row["record_type"]
                    let id: String = row["record_id"]
                    position = [version, type, id]
                    guard let kind = SyncRecordKind(rawValue: type) else { throw KnotError.storeDamaged }
                    let key = SyncRecordKey(kind, id)
                    let value = try tx.syncValue(key)
                    let remoteDeleted: Bool = row["remote_deleted"] ?? false
                    let candidate = try SyncPendingRecord(
                        key: key, value: remoteDeleted && value?.deletedAt != nil ? nil : value?.wireValue,
                        systemFields: tx.store.syncPrivacy.open(row["system_fields"]),
                        opaqueFields: tx.store.syncPrivacy.openOpaqueFields(row["opaque_fields"]),
                        version: version, ticket: UUID())
                    if requirePublishedAttachment, case .segment(let segment, _) = candidate.value,
                        segment.deletedAt == nil, let id = segment.assetID, let asset = try tx.asset(id),
                        asset.availability == .local,
                        try tx.attachmentNeedsUpload(id, zone: zone)
                    {
                        continue
                    }
                    switch select(candidate) {
                    case .skip: continue
                    case .recordTooLarge:
                        try tx.isolate(key, version: version, zone: zone)
                        if isolated == nil || (isolated?.key.kind == .setting && key.kind != .setting) {
                            isolated = candidate
                        }
                    case .include(let size):
                        guard size >= 0 else { throw KnotError.unexpected }
                        if !result.isEmpty && size > byteBudget - bytes { return (result, isolated) }
                        try tx.db.execute(
                            sql: "INSERT INTO sync_handed_out VALUES (?, ?, ?, ?)",
                            arguments: [send.uuidString, type, id, candidate.ticket.uuidString])
                        result.append(candidate)
                        bytes = min(size, byteBudget - bytes) + bytes
                        if result.count == min(limit, 250) || bytes == byteBudget { return (result, isolated) }
                    }
                }
            }
            return (result, isolated)
        }
        didIsolate(selection.1)
        return selection.0
    }

    public func recordSentBatch(
        _ records: [SyncSentRecord], send: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.sendID == send.uuidString, let zone = try control.activeZone(),
                let partition = control.partition
            else { throw KnotError.cancelled }
            for entry in records {
                let record = entry.record
                let key = record.key
                let handedOut: StatementArguments = [
                    send.uuidString, key.kind.rawValue, key.id, record.ticket.uuidString,
                ]
                let found =
                    try Bool.fetchOne(
                        tx.db,
                        sql: """
                            SELECT EXISTS (SELECT 1 FROM sync_handed_out WHERE send_id = ?
                                AND record_type = ? AND record_id = ? AND ticket = ?)
                            """, arguments: handedOut) ?? false
                guard found else { continue }
                switch entry.outcome {
                case .retry: break
                case .unknownItem:
                    try tx.recoverUnknownItem(record, zone: zone, partition: partition)
                case .recordTooLarge: try tx.isolate(key, version: record.version, zone: zone)
                case .saved(let fields, let date):
                    guard let value = record.value else { throw KnotError.unexpected }
                    try tx.observeServerDate(date, partition: partition)
                    try tx.storeEvidence(
                        key, zone: zone, fields: fields, digest: value.digest(), text: value.textDigest,
                        version: record.version, opaque: record.opaqueFields, serverDate: date,
                        softDeletedAt: value.deletedAt)
                    if let deletedAt = value.deletedAt, try tx.syncValue(key)?.deletedAt == deletedAt {
                        try tx.markServerDelete(key, at: deletedAt, serverDate: date, zone: zone)
                    }
                    try tx.acknowledge(record)
                case .deleted(let date):
                    guard record.value == nil else { throw KnotError.unexpected }
                    try tx.observeServerDate(date, partition: partition)
                    try tx.storeEvidence(key, zone: zone, serverDate: date)
                    try tx.acknowledge(record, remoteDeleted: true)
                }
                // Release the outstanding ticket but retain the send's exclusion until endSend.
                try tx.db.execute(
                    sql: """
                        UPDATE sync_handed_out SET ticket = NULL WHERE send_id = ?
                            AND record_type = ? AND record_id = ? AND ticket = ?
                        """, arguments: handedOut)
            }
        }
    }

    /// Isolate one version. An edit writes a new version and makes it eligible again.
    public func isolateOversize(
        _ record: SyncPendingRecord, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard let zone = try control.activeZone() else { throw KnotError.cancelled }
            try tx.isolate(record.key, version: record.version, zone: zone)
        }
    }
}

extension StoreTransaction {
    // SyncCore starts a new inventory once its persisted consent is this old.
    var keepLocalConsentCutoff: Double { now().stored - 30 * 86_400 }

    func hasActiveKeepLocalConsent(_ evidence: Row?) -> Bool {
        guard let date: Double = evidence?["keep_local_at"] else { return false }
        return date > keepLocalConsentCutoff
    }

    func recoverUnknownItem(
        _ record: SyncPendingRecord, zone: StatementArguments, partition: StatementArguments
    ) throws {
        let key = record.key
        let prior = try evidence(key, zone: zone)
        if record.value == nil, record.systemFields == nil,
            (prior?["system_fields"] as Data?) == nil
        {
            try acknowledge(record, remoteDeleted: true)
            return
        }
        guard let archive = record.systemFields else { return }
        guard try store.syncPrivacy.open(prior?["system_fields"]) == archive else { return }
        if key.kind == .note || key.kind == .segment,
            !hasActiveKeepLocalConsent(prior),
            (prior?["synced_digest"] as Data?) != nil || (prior?["held_live_digest"] as Data?) != nil
        {
            // A failed save alone cannot distinguish a purge from zone loss. Fetch
            // an inventory bound to the same sentinel before retrying this record.
            try db.execute(
                sql: """
                    UPDATE sync_state SET inventory_zone_identity = zone_identity, state_serialization = NULL
                    WHERE account_digest = ? AND environment = ?;
                    UPDATE sync_control SET fetch_ready = 0 WHERE singleton = 1;
                    """, arguments: partition)
        } else {
            try db.execute(
                sql: """
                    UPDATE sync_record SET system_fields = NULL
                    WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                        AND record_type = ? AND record_id = ?
                    """, arguments: zone + [key.kind.rawValue, key.id])
        }
    }

    func syncValue(_ key: SyncRecordKey) throws -> SyncValue? {
        switch key.kind {
        case .note:
            return try note(Stored.id(key.id)).map(SyncValue.note)
        case .segment:
            guard let segment = try segment(Stored.id(key.id)) else { return nil }
            let known = try segment.assetID.flatMap { id in try asset(id)?.upload }
            let upload =
                try known
                ?? String.fetchOne(
                    db, sql: "SELECT sync_asset_upload FROM segment WHERE id = ? AND asset_id IS NOT NULL",
                    arguments: [key.id]
                ).map(AssetUpload.init(rawValue:))
            return .segment(segment, assetUpload: upload)
        case .setting:
            guard let setting = SettingKey(rawValue: key.id), setting.scope == .synced else {
                throw KnotError.storeDamaged
            }
            return try String.fetchOne(db, sql: "SELECT value FROM setting WHERE key = ?", arguments: [key.id])
                .map { .setting(setting, value: $0) }
        case .asset:
            return try asset(Stored.id(key.id)).map(SyncValue.asset)
        }
    }

    func queuedVersion(_ key: SyncRecordKey) throws -> Int64? {
        try Int64.fetchOne(
            db, sql: "SELECT version FROM change_log WHERE record_type = ? AND record_id = ?",
            arguments: [key.kind.rawValue, key.id])
    }

    func dequeue(_ key: SyncRecordKey) throws {
        try db.execute(
            sql: "DELETE FROM change_log WHERE record_type = ? AND record_id = ?",
            arguments: [key.kind.rawValue, key.id])
    }

    func acknowledge(_ record: SyncPendingRecord, remoteDeleted: Bool = false) throws {
        let current = try syncValue(record.key)
        guard try (remoteDeleted && current?.deletedAt != nil) || current?.digest() == record.value?.digest()
        else { return }
        try db.execute(
            sql: "DELETE FROM change_log WHERE record_type = ? AND record_id = ? AND version = ?",
            arguments: [record.key.kind.rawValue, record.key.id, record.version])
    }

    func isolate(_ key: SyncRecordKey, version: Int64, zone: StatementArguments) throws {
        guard try queuedVersion(key) == version else { return }
        try db.execute(
            sql: """
                INSERT INTO sync_record (account_digest, environment, zone_identity, record_type, record_id, oversize_version)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT (account_digest, environment, zone_identity, record_type, record_id)
                DO UPDATE SET oversize_version = excluded.oversize_version
                """, arguments: zone + [key.kind.rawValue, key.id, version])
    }

    func evidence(_ key: SyncRecordKey, zone: StatementArguments) throws -> Row? {
        try Row.fetchOne(
            db,
            sql: """
                SELECT * FROM sync_record WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                    AND record_type = ? AND record_id = ?
                """, arguments: zone + [key.kind.rawValue, key.id])
    }

    func storeEvidence(
        _ key: SyncRecordKey, zone: StatementArguments, fields: Data? = nil, digest: Data? = nil,
        text: Data? = nil, version: Int64? = nil, opaque: Data? = nil, serverDate: Date, softDeletedAt: Date? = nil
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO sync_record (account_digest, environment, zone_identity, record_type, record_id,
                    system_fields, synced_digest, synced_text_digest, synced_deleted_at, synced_version, remote_deleted,
                    server_modified_at, server_deleted_at, opaque_fields, opaque_fields_floor)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (account_digest, environment, zone_identity, record_type, record_id) DO UPDATE SET
                    system_fields = excluded.system_fields, synced_digest = excluded.synced_digest,
                    synced_text_digest = excluded.synced_text_digest, synced_deleted_at = excluded.synced_deleted_at,
                    synced_version = excluded.synced_version,
                    remote_deleted = excluded.remote_deleted, server_modified_at = excluded.server_modified_at,
                    server_deleted_at = excluded.server_deleted_at,
                    opaque_fields = CASE WHEN excluded.synced_version IS NULL AND excluded.synced_digest IS NOT NULL
                        AND excluded.server_modified_at <= sync_record.opaque_fields_floor THEN sync_record.opaque_fields
                        ELSE excluded.opaque_fields END,
                    opaque_fields_floor = CASE WHEN excluded.synced_version IS NULL AND excluded.synced_digest IS NOT NULL
                        AND excluded.server_modified_at <= sync_record.opaque_fields_floor
                        THEN sync_record.opaque_fields_floor ELSE excluded.opaque_fields_floor END,
                    keep_local_at = CASE WHEN excluded.synced_version IS NULL AND excluded.synced_digest IS NOT NULL
                        AND excluded.synced_deleted_at IS NULL
                        THEN sync_record.keep_local_at END,
                    declined_delete_at = CASE WHEN excluded.synced_digest IS NOT NULL AND (
                        (excluded.synced_version IS NULL AND excluded.synced_deleted_at IS NULL)
                        OR (excluded.synced_version IS NOT NULL
                            AND excluded.server_modified_at <= sync_record.declined_delete_at))
                        THEN sync_record.declined_delete_at END,
                    held_live_digest = NULL
                WHERE sync_record.server_modified_at IS NULL
                    OR sync_record.server_modified_at <= excluded.server_modified_at
                """,
            arguments: zone + [
                key.kind.rawValue, key.id, try store.syncPrivacy.seal(fields), digest, text,
                softDeletedAt?.stored, version, digest == nil,
                serverDate.stored, digest == nil ? serverDate.stored : nil,
                try store.syncPrivacy.sealOpaqueFields(opaque),
                digest != nil && opaque == nil ? serverDate.stored : nil,
            ])
    }

    func observeServerDate(_ date: Date, partition: StatementArguments) throws {
        let seconds = date.timeIntervalSinceReferenceDate
        try db.execute(
            sql: """
                UPDATE sync_state SET newest_server_date = MAX(COALESCE(newest_server_date, ?), ?)
                WHERE account_digest = ? AND environment = ?
                """, arguments: [seconds, seconds] + partition)
    }

    func enqueue(_ key: SyncRecordKey) throws {
        try db.execute(
            sql: """
                UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
                INSERT INTO change_log (record_type, record_id, version)
                    SELECT ?, ?, next_version FROM sync_control WHERE singleton = 1
                    ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version
                """, arguments: [key.kind.rawValue, key.id])
    }

    func requeueRetainedRecords() throws {
        try db.execute(
            sql: """
                UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
                INSERT INTO change_log (record_type, record_id, version)
                SELECT kind, id, next_version FROM sync_control CROSS JOIN (
                    SELECT 'note' AS kind, id FROM note WHERE sendable = 1
                    UNION ALL SELECT 'segment', id FROM segment
                        WHERE state NOT IN ('typed.draft', 'voice.recording', 'ink.drawing')
                    UNION ALL SELECT 'setting', key FROM setting WHERE key IN ('append_window', 'cleanup_enabled', 'english_variant')
                ) WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
                """)
    }
}
