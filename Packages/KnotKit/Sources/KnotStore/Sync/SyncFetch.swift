import Foundation
import GRDB
import KnotCore

extension SyncRepository {
    /// Reuses durable staging after interruption. When the adapter starts a fresh full
    /// inventory from the beginning, it must also restart the seen set.
    public func beginFetch(
        fullInventory: Bool, restartInventory: Bool = false, generation: SyncGeneration
    ) async throws(KnotError) -> UUID {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard try control.activeZone() != nil, control.question == nil else { throw KnotError.cancelled }
            try control.clearSend()
            try tx.db.execute(sql: "UPDATE sync_control SET fetch_ready = 0 WHERE singleton = 1")
            if let existing = control.fetchID, let id = UUID(uuidString: existing) {
                if fullInventory && (restartInventory || !control.inventory) {
                    try tx.db.execute(sql: "DELETE FROM sync_seen WHERE fetch_id = ?", arguments: [existing])
                    try tx.db.execute(sql: "UPDATE sync_control SET inventory = 1 WHERE singleton = 1")
                }
                return id
            }
            let id = UUID()
            try tx.db.execute(
                sql: "UPDATE sync_control SET fetch_id = ?, inventory = ? WHERE singleton = 1",
                arguments: [id.uuidString, fullInventory])
            return id
        }
    }

    public func applyFetchedBatch(
        _ records: [SyncFetchedRecord], deletions: [SyncRemoteDeletion] = [], fetch: UUID,
        generation: SyncGeneration
    ) async throws(KnotError) -> Set<SyncRecordKey> {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.fetchID == fetch.uuidString, control.question == nil,
                let zone = try control.activeZone(), let partition = control.partition
            else { throw KnotError.cancelled }
            return try tx.store.syncTriggers.duringApply {
                var merge = SyncMerge(tx: tx, zone: zone, fetchID: fetch.uuidString)
                for record in records {
                    try tx.observeServerDate(record.serverDate, partition: partition)
                    if control.inventory { try merge.see(record.value.key) }
                    try merge.apply(record)
                }
                for deletion in deletions {
                    try tx.observeServerDate(deletion.serverDate, partition: partition)
                    let previous = try tx.evidence(deletion.key, zone: zone)
                    if let known: Double = previous?["server_modified_at"], known > deletion.serverDate.stored {
                        continue
                    }
                    try merge.hold(deletion.key, at: deletion.serverDate, serverDate: deletion.serverDate, hard: true)
                }
                return try merge.finish()
            }
        }
    }

    /// A partial fetch cannot delete or orphan anything. The next successful fetch can
    /// settle staging left by earlier batches and earlier launches.
    public func settleFetch(
        _ fetch: UUID, everyZoneSucceeded: Bool, largeDeleteShare: Double = 0.1, generation: SyncGeneration
    ) async throws(KnotError) -> Set<SyncRecordKey> {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.fetchID == fetch.uuidString, control.question == nil,
                let zone = try control.activeZone(), let partition = control.partition
            else { throw KnotError.cancelled }
            guard everyZoneSucceeded else { return [] }
            guard (0...1).contains(largeDeleteShare) else { throw KnotError.unexpected }
            return try tx.store.syncTriggers.duringApply {
                var merge = SyncMerge(tx: tx, zone: zone, fetchID: fetch.uuidString)
                if control.inventory, let newest: Double = try control.state()?["newest_server_date"] {
                    try merge.holdMissingInventory(at: Date(stored: newest))
                }
                let counts = try merge.deletionCounts()
                if counts.deleted > 0, Double(counts.deleted) > Double(counts.total) * largeDeleteShare {
                    try control.setQuestion(.largeDelete(notes: counts.deleted, ofTotal: counts.total))
                    return []
                }

                try merge.applyHeldDeletions()
                try merge.settleOrphans()
                try control.clearFetch()
                try tx.db.execute(sql: "UPDATE sync_control SET fetch_ready = 1 WHERE singleton = 1")
                try tx.db.execute(
                    sql: "UPDATE sync_state SET last_sync_at = ? WHERE account_id = ? AND environment = ?",
                    arguments: [tx.now().stored] + partition)
                return try merge.finish()
            }
        }
    }
}

struct SyncMerge {
    let tx: StoreTransaction
    let zone: StatementArguments
    let fetchID: String
    var queued: Set<SyncRecordKey> = []
    var touched: Set<NoteID> = []

    var db: Database { tx.db }

    mutating func finish() throws -> Set<SyncRecordKey> {
        for id in touched.sorted() { try tx.touch(id, counter: tx.nextCounter(), at: tx.now()) }
        for key in queued.sorted(by: { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) }) {
            try tx.enqueue(key)
        }
        return queued
    }

    func see(_ key: SyncRecordKey) throws {
        try db.execute(
            sql: "INSERT OR IGNORE INTO sync_seen VALUES (?, ?, ?)",
            arguments: [fetchID, key.kind.rawValue, key.id])
    }

    func hold(_ key: SyncRecordKey, at date: Date, serverDate: Date, hard: Bool) throws {
        try db.execute(
            sql: """
                INSERT INTO sync_held VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT (fetch_id, record_type, record_id) DO UPDATE SET
                    deleted_at = MIN(deleted_at, excluded.deleted_at),
                    server_date = CASE WHEN hard = 1 OR excluded.hard = 1 THEN MAX(server_date, excluded.server_date)
                        ELSE MIN(server_date, excluded.server_date) END,
                    hard = MAX(hard, excluded.hard)
                """, arguments: [fetchID, key.kind.rawValue, key.id, date.stored, serverDate.stored, hard])
    }

    func holdMissingInventory(at date: Date) throws {
        try db.execute(
            sql: """
                INSERT OR IGNORE INTO sync_held (fetch_id, record_type, record_id, deleted_at, server_date, hard)
                SELECT ?, r.record_type, r.record_id, ?, ?, 1 FROM sync_record AS r
                WHERE r.account_id = ? AND r.environment = ? AND r.zone_identity = ?
                    AND r.record_type IN ('note', 'segment') AND r.remote_deleted = 0 AND r.synced_digest IS NOT NULL
                    AND NOT EXISTS (SELECT 1 FROM sync_seen AS s WHERE s.fetch_id = ?
                        AND s.record_type = r.record_type AND s.record_id = r.record_id)
                    AND NOT EXISTS (SELECT 1 FROM change_log AS c
                        WHERE c.record_type = r.record_type AND c.record_id = r.record_id)
                """, arguments: [fetchID, date.stored, date.stored] + zone + [fetchID])
    }

    func deletionCounts() throws -> (deleted: Int, total: Int) {
        let total =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM note WHERE deleted_at IS NULL AND EXISTS (
                        SELECT 1 FROM segment WHERE note_id = note.id AND deleted_at IS NULL)
                    """) ?? 0
        let deleted =
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM sync_held AS h JOIN note AS n ON n.id = h.record_id
                    WHERE h.fetch_id = ? AND h.record_type = 'note' AND n.deleted_at IS NULL
                        AND EXISTS (SELECT 1 FROM segment WHERE note_id = n.id AND deleted_at IS NULL)
                        AND NOT EXISTS (SELECT 1 FROM segment AS s WHERE s.note_id = n.id
                            AND s.state IN ('typed.draft', 'voice.recording', 'ink.drawing'))
                        AND (h.hard = 0 OR NOT EXISTS (
                            SELECT 1 FROM segment AS s JOIN change_log AS c
                            ON c.record_type = 'segment' AND c.record_id = s.id WHERE s.note_id = n.id))
                        AND (h.hard = 0 OR NOT EXISTS (SELECT 1 FROM change_log AS c
                            WHERE c.record_type = 'note' AND c.record_id = n.id))
                    """, arguments: [fetchID]) ?? 0
        return (deleted, total)
    }

    mutating func applyHeldDeletions() throws {
        let rows = try Row.fetchAll(
            db, sql: "SELECT * FROM sync_held WHERE fetch_id = ? ORDER BY record_type, record_id", arguments: [fetchID])
        for row in rows {
            guard let kind = SyncRecordKind(rawValue: row["record_type"]) else { throw KnotError.storeDamaged }
            let key = SyncRecordKey(kind, row["record_id"])
            let date = Date(stored: row["deleted_at"])
            let serverDate = Date(stored: row["server_date"])
            let hard: Bool = row["hard"]
            if hard, try tx.queuedVersion(key) != nil { continue }
            switch kind {
            case .note:
                if var note = try tx.note(Stored.id(key.id)) {
                    let segments = try tx.segments(inNote: note.id)
                    if try segments.contains(where: { segment in
                        if segment.state.isCapturing { return true }
                        guard hard else { return false }
                        return try tx.queuedVersion(SyncRecordKey(.segment, segment.id.description)) != nil
                    }) {
                        continue
                    }
                    if note.deletedAt == nil || date < (note.deletedAt ?? date) {
                        note.deletedAt = date
                        try tx.put(note)
                        touched.insert(note.id)
                        for segment in segments where segment.startedAt > date {
                            if let target = try destination(for: segment, settleMissing: true) {
                                try move(segment, to: target)
                            }
                        }
                    }
                }
            case .segment:
                if var segment = try tx.segment(Stored.id(key.id)), !segment.state.isCapturing,
                    segment.deletedAt == nil || date < (segment.deletedAt ?? date)
                {
                    segment.deletedAt = date
                    try tx.put(segment)
                    touched.insert(segment.noteID)
                }
                try db.execute(
                    sql: """
                        DELETE FROM sync_orphan WHERE account_id = ? AND environment = ?
                            AND zone_identity = ? AND record_id = ?
                        """, arguments: zone + [key.id])
            case .asset, .setting: break
            }
            if hard { try tx.storeEvidence(key, zone: zone, serverDate: serverDate) }
            if kind == .note || kind == .segment {
                try tx.markServerDelete(key, at: date, serverDate: serverDate, zone: zone)
            }
        }
    }

    mutating func settleOrphans(parent: NoteID? = nil) throws {
        let rows: [Row]
        if let parent {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT payload FROM sync_orphan INDEXED BY sync_orphan_parent
                    WHERE account_id = ? AND environment = ? AND zone_identity = ? AND note_id = ?
                    ORDER BY record_id
                    """, arguments: zone + [parent.description])
        } else {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT payload FROM sync_orphan
                    WHERE account_id = ? AND environment = ? AND zone_identity = ? ORDER BY record_id
                    """, arguments: zone)
        }
        for row in rows {
            let record = try JSONDecoder().decode(SyncFetchedRecord.self, from: row["payload"])
            try apply(record, settlingOrphans: parent == nil)
        }
    }

    mutating func destination(for segment: Segment, settleMissing: Bool) throws -> NoteID? {
        var id = segment.noteID
        while true {
            if let note = try tx.note(id) {
                if let deleted = note.deletedAt, id != segment.noteID || segment.startedAt > deleted {
                    id = .successor(ofDeleted: id)
                    continue
                }
                return id
            }
            if try tx.isPurged(SyncRecordKey(.note, id.description)) || (id == segment.noteID && settleMissing) {
                id = .successor(ofDeleted: id)
                continue
            }
            guard id != segment.noteID else { return nil }
            try tx.put(Note(id: id, createdAt: segment.startedAt, lastCaptureEndedAt: segment.latestTime))
            queued.insert(SyncRecordKey(.note, id.description))
            return id
        }
    }

    mutating func move(_ segment: Segment, to target: NoteID) throws {
        guard segment.noteID != target else { return }
        let copies = try conflictCopies(of: segment.id)
        try tx.carry(segment.id, to: target)
        try dropInvalidTitle(in: segment.noteID)
        queued.insert(SyncRecordKey(.segment, segment.id.description))
        for id in copies { queued.insert(SyncRecordKey(.segment, id)) }
        touched.formUnion([segment.noteID, target])
    }

    func conflictCopies(of segment: SegmentID) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT id FROM segment WHERE conflict_of = ?", arguments: [segment.description])
    }
}
