import Foundation
import GRDB
import KnotCore
import Synchronization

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
                    try control.clearSeen(existing)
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
        _ records: [SyncFetchedRecord], deletions: [SyncRemoteDeletion] = [],
        opaqueRecords: [SyncFetchedOpaqueRecord] = [], opaqueDeletions: [SyncOpaqueDeletion] = [], fetch: UUID,
        generation: SyncGeneration
    ) async throws(KnotError) -> Set<SyncRecordKey> {
        let settingsPublication = Mutex<(settings: StoreSettings.Synced, order: Int)?>(nil)
        let result: (Set<SyncRecordKey>, Bool) = try await write { tx, control in
            _ = try control.checked(generation)
            guard control.fetchID == fetch.uuidString, control.question == nil,
                let zone = try control.activeZone(), let partition = control.partition
            else { throw KnotError.cancelled }
            return try tx.store.syncTriggers.duringApply {
                var merge = SyncMerge(tx: tx, zone: zone, fetchID: fetch.uuidString, inventory: control.inventory)
                for record in records {
                    try tx.observeServerDate(record.serverDate, partition: partition)
                    if control.inventory { try merge.see(record.value.key) }
                    try merge.apply(record)
                }
                for deletion in deletions {
                    try tx.observeServerDate(deletion.serverDate, partition: partition)
                    guard try !merge.supersedesDeletion(deletion.key, at: deletion.serverDate) else { continue }
                    try merge.hold(deletion.key, at: deletion.serverDate, serverDate: deletion.serverDate, hard: true)
                }
                for record in opaqueRecords {
                    try tx.observeServerDate(record.serverDate, partition: partition)
                    try tx.storeOpaque(record, zone: zone, seen: control.inventory ? fetch.uuidString : nil)
                }
                for deletion in opaqueDeletions {
                    try tx.observeServerDate(deletion.serverDate, partition: partition)
                    try merge.holdOpaqueDeletion(deletion)
                }
                if merge.settingsChanged {
                    let synced = try StoreSettings.synced(in: tx.db)
                    let updates = tx.store.syncSettings
                    tx.db.afterNextTransaction { _ in
                        let order = updates.nextPublication()
                        settingsPublication.withLock { $0 = (synced, order) }
                    }
                }
                return (try merge.finish(), merge.retiredFile)
            }
        }
        if let publication = settingsPublication.withLock({ $0 }) {
            notes.database.syncSettings.publish(publication.settings, order: publication.order)
        }
        if result.1 { await removeRetiredFiles() }
        return result.0
    }

    /// A CloudKit hard deletion has no timestamp. The completed inventory supplies
    /// the verified absence and its server-date horizon at settlement.
    public func removeFromInventory(
        known: [SyncRecordKey], opaque: [SyncOpaqueKey], fetch: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.fetchID == fetch.uuidString, control.inventory, control.question == nil,
                let zone = try control.activeZone()
            else { throw KnotError.cancelled }
            for key in known {
                try tx.db.execute(
                    sql: "DELETE FROM sync_seen WHERE fetch_id = ? AND record_type = ? AND record_id = ?",
                    arguments: [fetch.uuidString, key.kind.rawValue, key.id])
                if key.kind == .segment {
                    try tx.db.execute(
                        sql: """
                            DELETE FROM sync_orphan WHERE account_digest = ? AND environment = ?
                                AND zone_identity = ? AND record_id = ?
                            """,
                        arguments: zone + [key.id])
                }
            }
            for key in opaque {
                try tx.db.execute(
                    sql: """
                        UPDATE sync_opaque_record SET seen_fetch = NULL WHERE \(StoreTransaction.opaqueZonePredicate)
                            AND zone_name = ? AND record_type = ? AND record_id = ?
                        """,
                    arguments: zone + [key.zoneName, key.recordType, key.recordID])
            }
        }
    }

    /// A partial fetch cannot delete or orphan anything. The next successful fetch can
    /// settle staging left by earlier batches and earlier launches.
    /// Pass the zone names where the adapter enumerated unknown record kinds in a full inventory.
    public func settleFetch(
        _ fetch: UUID, everyZoneSucceeded: Bool,
        opaqueInventoryZones: Set<String> = [], generation: SyncGeneration
    ) async throws(KnotError) -> Set<SyncRecordKey> {
        let result: Set<SyncRecordKey> = try await write { tx, control in
            _ = try control.checked(generation)
            guard control.fetchID == fetch.uuidString, control.question == nil,
                let zone = try control.activeZone(), let partition = control.partition
            else { throw KnotError.cancelled }
            guard everyZoneSucceeded else { return [] }
            return try tx.store.syncTriggers.duringApply {
                var merge = SyncMerge(tx: tx, zone: zone, fetchID: fetch.uuidString, inventory: control.inventory)
                let state = try control.state()
                if control.inventory {
                    let newest = try merge.inventoryHorizon(observed: state?["newest_server_date"])
                    if let newest { try merge.holdMissingInventory(at: Date(stored: newest)) }
                    try merge.holdMissingOpaqueRecords(in: opaqueInventoryZones, newest: newest)
                }
                try merge.applySettlement()
                try control.clearFetch()
                let requiresInventory = !control.inventory && SyncControl.requiresInventory(state)
                try tx.db.execute(
                    sql: """
                        UPDATE sync_control SET fetch_ready = ? WHERE singleton = 1;
                        UPDATE sync_state SET last_sync_at = ?,
                            inventory_zone_identity = CASE WHEN ? THEN zone_identity END
                            WHERE account_digest = ? AND environment = ?;
                        """, arguments: [!requiresInventory, tx.now().stored, requiresInventory] + partition)
                return try merge.finish()
            }
        }
        if everyZoneSucceeded { await removeRetiredFiles() }
        return result
    }

    /// The old pause was written only after a completed, same-zone fetch had staged its
    /// deletions, including any inferred by inventory. Transitions clear the fetch ID.
    package func recoverLargeDelete(
        in scope: (account: String, environment: SyncEnvironment, zone: UUID)?, generation: SyncGeneration
    ) async throws(KnotError) -> (held: Int, applied: Bool)? {
        let recovery: (held: Int, applied: Bool)? = try await write { tx, control in
            _ = try control.checked(generation)
            guard case .largeDelete = control.question else { return nil }

            let held = try Int.fetchOne(tx.db, sql: "SELECT COUNT(*) FROM sync_held") ?? 0
            let applied: Bool
            if held > 0, let scope, let fetchID = control.fetchID, let zone = try control.activeZone(),
                (control.row["account_digest"] as String?) == tx.store.syncPrivacy.partition(scope.account),
                (control.row["environment"] as String?) == scope.environment.rawValue,
                (try control.state()?["zone_identity"] as String?) == scope.zone.uuidString,
                try Bool.fetchOne(
                    tx.db, sql: "SELECT NOT EXISTS (SELECT 1 FROM sync_held WHERE fetch_id != ?)",
                    arguments: [fetchID]) == true
            {
                try tx.store.syncTriggers.duringApply {
                    var merge = SyncMerge(tx: tx, zone: zone, fetchID: fetchID, inventory: control.inventory)
                    try merge.applySettlement()
                    try control.clearFetch()
                    _ = try merge.finish()
                }
                applied = true
            } else {
                // A missing fetch ID can leave rows that clearFetch cannot address.
                try tx.db.execute(
                    sql: """
                        DELETE FROM sync_held;
                        DELETE FROM sync_seen;
                        UPDATE sync_opaque_record SET seen_fetch = NULL WHERE seen_fetch IS NOT NULL;
                        UPDATE sync_control SET fetch_id = NULL, inventory = 0 WHERE singleton = 1;
                        """)
                applied = false
            }

            // The token may already be past dropped deletions. The old inventory pause
            // also invalidated its inventory marker, so repeat inventory in that case.
            if !applied || control.inventory, let partition = control.partition {
                try tx.db.execute(
                    sql: """
                        UPDATE sync_state SET state_serialization = NULL
                        WHERE account_digest = ? AND environment = ?
                        """, arguments: partition)
            }
            try tx.db.execute(sql: "UPDATE sync_control SET fetch_ready = 0 WHERE singleton = 1")
            try control.setQuestion(nil)
            return (held, applied)
        }
        if recovery?.applied == true { await removeRetiredFiles() }
        return recovery
    }

    private func removeRetiredFiles() async {
        let database = notes.database
        let repository = AssetRepository(locations: database.locations, database: database)
        // The intent survives a failed unlink or an interruption after the merge commits.
        await Task.detached {
            let pending = try? await read { control in
                let rows = try Row.fetchAll(
                    control.db,
                    sql: "SELECT id, pending_file_kind FROM retired_asset WHERE pending_file_kind IS NOT NULL")
                return rows.compactMap { row -> (AssetID, AssetKind)? in
                    guard let uuid = UUID(uuidString: row["id"]) else { return nil }
                    let kind = AssetKind(rawValue: row["pending_file_kind"])
                    guard !kind.isUnknown else { return nil }
                    return (AssetID(uuid: uuid), kind)
                }
            }
            for (id, kind) in pending ?? [] {
                do {
                    try await repository.remove(id, kind: kind, unpublished: false, confirmAbsence: true)
                    try await write { tx, _ in
                        try tx.db.execute(
                            sql: "UPDATE retired_asset SET pending_file_kind = NULL WHERE id = ?",
                            arguments: [id.description])
                    }
                } catch {
                    // Retry the retained intent after a subsequent fetch.
                    continue
                }
            }
        }.value
    }
}

struct SyncMerge {
    let tx: StoreTransaction
    let zone: StatementArguments
    let fetchID: String
    let inventory: Bool
    var queued: Set<SyncRecordKey> = []
    var touched: Set<NoteID> = []
    var settingsChanged = false
    var retiredFile = false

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

    func hold(
        _ key: SyncRecordKey, at date: Date, serverDate: Date, hard: Bool, softRecord: Data? = nil
    ) throws {
        try hold(
            type: key.kind.rawValue, id: key.id, at: date, serverDate: serverDate, hard: hard, softRecord: softRecord)
    }

    func hold(type: String, id: String, at date: Date, serverDate: Date, hard: Bool, softRecord: Data? = nil) throws {
        try db.execute(
            sql: """
                INSERT INTO sync_held VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (fetch_id, record_type, record_id) DO UPDATE SET
                    deleted_at = MIN(deleted_at, excluded.deleted_at),
                    server_date = MAX(server_date, excluded.server_date),
                    hard = MAX(hard, excluded.hard),
                    soft_record = CASE WHEN excluded.server_date >= server_date
                        THEN excluded.soft_record ELSE soft_record END
                """, arguments: [fetchID, type, id, date.stored, serverDate.stored, hard, softRecord])
    }

    func inventoryHorizon(observed: Double?) throws -> Double? {
        let known = try Double.fetchOne(
            db,
            sql: """
                SELECT MAX(server_modified_at) FROM sync_record
                WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                """, arguments: zone)
        let opaque = try Double.fetchOne(
            db,
            sql: "SELECT MAX(server_date) FROM sync_opaque_record WHERE \(StoreTransaction.opaqueZonePredicate)",
            arguments: zone)
        return [observed, known, opaque].compactMap { $0 }.max()
    }

    func holdMissingInventory(at date: Date) throws {
        let missing = try Row.fetchAll(
            db,
            sql: """
                SELECT r.record_type, r.record_id
                FROM sync_record AS r
                WHERE r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                    AND r.record_type IN ('note', 'segment') AND (r.keep_local_at IS NULL OR r.keep_local_at <= ?)
                    AND (r.held_live_digest IS NOT NULL OR (r.remote_deleted = 0 AND r.synced_digest IS NOT NULL))
                    AND NOT EXISTS (SELECT 1 FROM sync_seen AS s WHERE s.fetch_id = ?
                        AND s.record_type = r.record_type AND s.record_id = r.record_id)
                """, arguments: zone + [tx.keepLocalConsentCutoff, fetchID])
        for row in missing {
            guard let kind = SyncRecordKind(rawValue: row["record_type"]) else { throw KnotError.storeDamaged }
            let key = SyncRecordKey(kind, row["record_id"])
            try db.execute(
                sql: """
                    INSERT INTO sync_held (fetch_id, record_type, record_id, deleted_at, server_date, hard)
                    VALUES (?, ?, ?, ?, ?, 1)
                    ON CONFLICT (fetch_id, record_type, record_id) DO UPDATE SET hard = 1, soft_record = NULL
                    WHERE sync_held.hard = 0
                    """, arguments: [fetchID, key.kind.rawValue, key.id, date.stored, date.stored])
        }
    }

    func isUnsentCapture(_ key: SyncRecordKey) throws -> Bool {
        guard try tx.queuedVersion(key) != nil else { return false }
        let evidence = try tx.evidence(key, zone: zone)
        return (evidence?["synced_digest"] as Data?) == nil && (evidence?["remote_deleted"] as Bool?) != true
    }

    func hasUnsentEdit(_ key: SyncRecordKey) throws -> Bool {
        guard try tx.queuedVersion(key) != nil else { return false }
        let prior: Data? = try tx.evidence(key, zone: zone)?["synced_digest"]
        return try tx.syncValue(key)?.digest() != prior
    }

    func supersedesDeletion(_ key: SyncRecordKey, at date: Date) throws -> Bool {
        let evidence = try tx.evidence(key, zone: zone)
        if declinesReplay(evidence, at: date) { return true }
        return try hasNewerSave(key, than: date, known: evidence?["server_modified_at"])
    }

    func declinesReplay(_ evidence: Row?, at date: Date) -> Bool {
        guard let declined: Double = evidence?["declined_delete_at"], declined >= date.stored else { return false }
        // A fresh inventory can reconsider expired consent. Incremental replays
        // and equal-date acknowledgements still honor the recorded deletion date.
        return !inventory || (evidence?["keep_local_at"] as Double?) == nil || tx.hasActiveKeepLocalConsent(evidence)
    }

    private func hasNewerSave(_ key: SyncRecordKey, than date: Date, known: Double?) throws -> Bool {
        if let known, known > date.stored { return true }
        guard key.kind == .segment else { return false }
        return try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS (SELECT 1 FROM sync_orphan WHERE account_digest = ? AND environment = ?
                    AND zone_identity = ? AND record_id = ? AND server_date > ?)
                """, arguments: zone + [key.id, date.stored]) ?? false
    }

    mutating func applySettlement() throws {
        try applyHeldDeletions()
        try applyHeldOpaqueDeletions()
        try settleOrphans()
    }

    func supersedeHeld(_ key: SyncRecordKey, with serverDate: Date) throws {
        try db.execute(
            sql: """
                DELETE FROM sync_held WHERE fetch_id = ? AND record_type = ? AND record_id = ? AND server_date < ?
                """, arguments: [fetchID, key.kind.rawValue, key.id, serverDate.stored])
    }

    mutating func applyHeldDeletions() throws {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT * FROM sync_held WHERE fetch_id = ? AND record_type != ? ORDER BY record_type, record_id",
            arguments: [fetchID, Self.opaqueDeletionKind])
        var relocate: [(NoteID, Date, Bool)] = []
        var purgedSegmentParents: Set<NoteID> = []
        var purgedSegments: [SegmentID] = []
        var purgedKeys: Set<SyncRecordKey> = []
        for row in rows {
            guard let kind = SyncRecordKind(rawValue: row["record_type"]) else { throw KnotError.storeDamaged }
            let key = SyncRecordKey(kind, row["record_id"])
            let date = Date(stored: row["deleted_at"])
            let serverDate = Date(stored: row["server_date"])
            let hard: Bool = row["hard"]
            let evidence = try tx.evidence(key, zone: zone)
            // Explicit replays were filtered on arrival. An inventory can independently
            // establish absence even when its newest observed date equals a declined event.
            guard try !hasNewerSave(key, than: serverDate, known: evidence?["server_modified_at"]) else { continue }
            if hard, kind == .segment, try isUnsentCapture(key),
                (evidence?["declined_delete_at"] as Double?) == nil
            {
                continue
            }
            if hard, kind == .setting || kind == .asset, try hasUnsentEdit(key) { continue }
            if !hard, try tx.isPurged(key) { continue }
            let softRecord: SyncFetchedRecord?
            if !hard, let payload = try tx.store.syncPrivacy.open(row["soft_record"]) {
                softRecord = try JSONDecoder().decode(SyncFetchedRecord.self, from: payload)
            } else {
                softRecord = nil
            }
            var localDeletedAt: Date?
            switch kind {
            case .note:
                if let softRecord, case .note(let incoming) = softRecord.value {
                    let evidence = try tx.evidence(key, zone: zone)
                    let merged = try applyNote(incoming, syncedDeletedAt: Stored.date(evidence?["synced_deleted_at"]))
                    if try SyncValue.note(merged).digest() != softRecord.value.digest() { queued.insert(key) }
                }
                if var note = try tx.note(Stored.id(key.id)) {
                    if note.deletedAt == nil || date < (note.deletedAt ?? date) {
                        note.deletedAt = date
                        try tx.put(note)
                        touched.insert(note.id)
                    }
                    localDeletedAt = note.deletedAt
                    relocate.append((note.id, note.deletedAt ?? date, hard))
                }
            case .segment:
                let id: SegmentID = try Stored.id(key.id)
                if hard { purgedSegments.append(id) }
                if var segment = try tx.segment(id), !segment.state.isCapturing {
                    if segment.deletedAt == nil || date < (segment.deletedAt ?? date) {
                        segment.deletedAt = date
                        try tx.put(segment)
                        touched.insert(segment.noteID)
                    }
                    localDeletedAt = segment.deletedAt
                    if hard { purgedSegmentParents.insert(segment.noteID) }
                }
                try db.execute(
                    sql: """
                        DELETE FROM sync_orphan WHERE account_digest = ? AND environment = ?
                            AND zone_identity = ? AND record_id = ? AND server_date <= ?
                        """, arguments: zone + [key.id, serverDate.stored])
            case .asset, .setting: break
            }
            if hard {
                try tx.storeEvidence(key, zone: zone, serverDate: serverDate)
                if kind == .note || kind == .segment {
                    try tx.dequeue(key)
                    purgedKeys.insert(key)
                }
            } else if let softRecord {
                try storeEvidence(softRecord, key: key, digest: softRecord.value.digest())
            }
            if let localDeletedAt {
                try tx.markServerDelete(key, at: localDeletedAt, serverDate: serverDate, zone: zone)
            }
        }
        // Make every deletion visible to the resolver before following a successor chain.
        for (id, date, hard) in relocate {
            for segment in try tx.segments(inNote: id) where segment.deletedAt == nil {
                let pending = hard ? try isUnsentCapture(SyncRecordKey(.segment, segment.id.description)) : false
                if segment.conflictOf != nil {
                    if pending, let copy = try tx.segment(segment.id), copy.noteID == id {
                        try preservePurgedConflictCopy(copy, needsSuccessor: true)
                    }
                    continue
                }
                let preserve = segment.state.isCapturing || pending
                guard preserve || (!hard && segment.startedAt > date) else { continue }
                if let target = try destination(for: segment, settleMissing: true, forceSuccessor: preserve) {
                    try move(segment, to: target)
                }
            }
        }
        // A segment can be purged even when its parent is still live.
        for id in purgedSegments {
            for copyID in try conflictCopies(of: id) {
                if let copy = try tx.segment(Stored.id(copyID)), copy.deletedAt == nil,
                    try isUnsentCapture(SyncRecordKey(.segment, copyID))
                {
                    let parentDeleted = try tx.note(copy.noteID)?.deletedAt != nil
                    try preservePurgedConflictCopy(copy, needsSuccessor: parentDeleted)
                }
            }
        }
        // A move can create a note the server has never seen. If the purge removed
        // its last live segment, there is nothing to publish for that note.
        for id in purgedSegmentParents where try !tx.hasLiveSegment(id) {
            let key = SyncRecordKey(.note, id.description)
            guard try tx.evidence(key, zone: zone) == nil else { continue }
            try tx.dequeue(key)
            queued.remove(key)
        }
        queued.subtract(purgedKeys)
    }

    private mutating func preservePurgedConflictCopy(_ copy: Segment, needsSuccessor: Bool) throws {
        var standalone = copy
        standalone.conflictOf = nil
        if needsSuccessor, let target = try destination(for: standalone, settleMissing: true, forceSuccessor: true) {
            try move(standalone, to: target)
        } else {
            try tx.put(standalone)
            touched.insert(standalone.noteID)
            queued.insert(SyncRecordKey(.segment, standalone.id.description))
        }
    }

    mutating func settleOrphans(parent: NoteID? = nil) throws {
        let rows: [Row]
        if let parent {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT payload FROM sync_orphan INDEXED BY sync_orphan_parent
                    WHERE account_digest = ? AND environment = ? AND zone_identity = ? AND note_id = ?
                    ORDER BY record_id
                    """, arguments: zone + [parent.description])
        } else {
            rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT payload FROM sync_orphan
                    WHERE account_digest = ? AND environment = ? AND zone_identity = ? ORDER BY record_id
                    """, arguments: zone)
        }
        for row in rows {
            guard let payload = try tx.store.syncPrivacy.open(row["payload"]) else { throw KnotError.storeDamaged }
            var stage = try JSONDecoder().decode(StagedSegment.self, from: payload)
            guard case .segment(_, let upload) = stage.server.value else { throw KnotError.storeDamaged }
            let key = SyncRecordKey(.segment, stage.segment.id.description)
            if try tx.isPurged(key) {
                try removeOrphan(stage.segment.id)
                continue
            }
            let local = try tx.segment(stage.segment.id)
            if let merged = try applySegment(&stage, local: local, upload: upload, settleMissing: parent == nil),
                try merged.digest() != stage.server.value.digest()
            {
                queued.insert(merged.key)
            }
        }
    }

    mutating func destination(
        for segment: Segment, settleMissing: Bool, forceSuccessor: Bool = false
    ) throws -> NoteID? {
        var id = forceSuccessor ? NoteID.successor(ofDeleted: segment.noteID) : segment.noteID
        while true {
            let parentKey = SyncRecordKey(.note, id.description)
            let local = try tx.note(id)
            if let local, local.deletedAt == nil { return id }
            if let removed: Bool = try tx.evidence(parentKey, zone: zone)?["remote_deleted"], removed {
                id = .successor(ofDeleted: id)
                continue
            }
            if let note = local {
                if let deleted = note.deletedAt, id != segment.noteID || segment.startedAt > deleted {
                    id = .successor(ofDeleted: id)
                    continue
                }
                return id
            }
            if try tx.isPurged(parentKey) || (id == segment.noteID && settleMissing) {
                id = .successor(ofDeleted: id)
                continue
            }
            guard id != segment.noteID else { return nil }
            try tx.put(Note(id: id, createdAt: segment.startedAt, lastCaptureEndedAt: segment.latestTime))
            if !segment.state.isCapturing { queued.insert(SyncRecordKey(.note, id.description)) }
            return id
        }
    }

    mutating func move(_ segment: Segment, to target: NoteID) throws {
        guard segment.noteID != target else { return }
        var moved = segment
        moved.noteID = target
        guard moved.noteGeneration < Int.max else { throw KnotError.unexpected }
        moved.noteGeneration += 1
        try tx.put(moved)
        try carryCopies(of: moved)
        if let captureID = try tx.owner(of: segment.id), var capture = try tx.captureRow(captureID),
            capture.capture.outcome == .open
        {
            capture.receiptNote = target
            try tx.put(capture)
        }
        try dropInvalidTitle(in: segment.noteID)
        if !moved.state.isCapturing {
            queued.insert(SyncRecordKey(.note, target.description))
            queued.insert(SyncRecordKey(.segment, segment.id.description))
        }
        touched.formUnion([segment.noteID, target])
    }

    mutating func carryCopies(of lead: Segment) throws {
        for id in try conflictCopies(of: lead.id) {
            guard var copy = try tx.segment(Stored.id(id)),
                copy.noteID != lead.noteID || copy.noteGeneration != lead.noteGeneration
            else { continue }
            touched.insert(copy.noteID)
            copy.noteID = lead.noteID
            copy.noteGeneration = lead.noteGeneration
            try tx.put(copy)
            queued.insert(SyncRecordKey(.segment, id))
        }
    }

    func conflictCopies(of segment: SegmentID) throws -> [String] {
        try String.fetchAll(db, sql: "SELECT id FROM segment WHERE conflict_of = ?", arguments: [segment.description])
    }
}
