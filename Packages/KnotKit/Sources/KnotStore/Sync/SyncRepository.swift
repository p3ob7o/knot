import Foundation
import GRDB
import KnotCore

/// The store side of the sync adapter. The adapter supplies server events and translates the
/// record values. The account identifier is an input to transition and is never returned.
public struct SyncRepository: Sendable {
    let notes: NoteRepository

    public init(notes: NoteRepository) { self.notes = notes }

    func write<Value: Sendable>(
        _ body: @escaping @Sendable (StoreTransaction, SyncControl) throws -> Value
    ) async throws(KnotError) -> Value {
        try await notes.write { tx in try .commit(body(tx, SyncControl(tx.db))) }
    }

    func read<Value: Sendable>(
        _ body: @escaping @Sendable (SyncControl) throws -> Value
    ) async throws(KnotError) -> Value {
        try await notes.read { tx in try body(SyncControl(tx.db)) }
    }

    /// Start and stop each advance the fence. Stop passes the run being stopped so an old stop
    /// cannot invalidate a newer run. Fetch staging survives a stop or a process death.
    public func beginRun() async throws(KnotError) -> SyncGeneration {
        try await write { tx, control in
            try control.clearSend()
            try tx.db.execute(
                sql: "UPDATE sync_control SET run_generation = run_generation + 1, fetch_ready = 0 WHERE singleton = 1")
            return try SyncControl(tx.db).generation
        }
    }

    public func stop(_ generation: SyncGeneration) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            try control.clearSend()
            try tx.db.execute(
                sql: "UPDATE sync_control SET run_generation = run_generation + 1, fetch_ready = 0 WHERE singleton = 1")
        }
    }

    /// Pass the account event's user record name and the build's signed environment.
    public func transitionAccount(
        _ accountID: String?, environment: SyncEnvironment, generation: SyncGeneration
    ) async throws(KnotError) -> SyncGeneration {
        try await write { tx, control in
            _ = try control.checked(generation)
            let accountID = accountID.map(tx.store.syncPrivacy.partition)
            let previous: String? = control.row["account_digest"]
            let previousEnvironment: String? = control.row["environment"]
            guard
                accountID != previous || environment.rawValue != previousEnvironment
                    || (accountID != nil) != control.signedIn
            else { return generation }
            if accountID == nil, !control.signedIn { return generation }

            try control.clearSend()
            if control.fetchID != nil, let partition = control.partition {
                try tx.db.execute(
                    sql: """
                        UPDATE sync_state SET state_serialization = NULL, last_sync_at = NULL
                        WHERE account_digest = ? AND environment = ?
                        """, arguments: partition)
            }
            try control.clearFetch()
            if let accountID {
                try tx.db.execute(
                    sql: "INSERT OR IGNORE INTO sync_state (account_digest, environment) VALUES (?, ?)",
                    arguments: [accountID, environment.rawValue])
            }
            try tx.db.execute(
                sql: """
                    UPDATE sync_control SET account_digest = ?, environment = ?, signed_in = ?,
                        account_generation = account_generation + 1, fetch_ready = 0 WHERE singleton = 1
                    """,
                arguments: [
                    accountID ?? previous, accountID == nil ? previousEnvironment : environment.rawValue,
                    accountID != nil,
                ])
            if accountID == nil {
                try control.setQuestion(.signedOut)
            } else if previous != nil, previous != accountID {
                try control.setQuestion(.accountChanged)
            } else if let accountID, previousEnvironment != nil, previousEnvironment != environment.rawValue {
                try tx.db.execute(
                    sql: """
                        UPDATE sync_state SET state_serialization = NULL, last_sync_at = NULL
                            WHERE account_digest = ? AND environment = ?;
                        UPDATE sync_record SET system_fields = NULL WHERE account_digest = ? AND environment = ?;
                        """, arguments: [accountID, environment.rawValue, accountID, environment.rawValue])
                try control.setQuestion(.environmentChanged)
            }
            return try SyncControl(tx.db).generation
        }
    }

    /// Bind a fetch to the observed Stream sentinel. Missing or replaced zones cannot settle
    /// held deletions. The adapter uses the returned fence after a replacement or loss.
    public func observeZone(
        _ identity: UUID?, loss: ZoneLoss = .deleted, generation: SyncGeneration
    ) async throws(KnotError) -> SyncGeneration {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.signedIn, let partition = control.partition else { return generation }
            let state = try control.state()
            let previous: String? = state?["zone_identity"]
            let observed = identity?.uuidString
            let known: Bool = state?["known_zone"] ?? false
            let hasState = (state?["state_serialization"] as Data?) != nil
            let explicitLoss = identity == nil && loss != .deleted
            let pending =
                explicitLoss
                ? try Bool.fetchOne(tx.db, sql: "SELECT EXISTS (SELECT 1 FROM change_log)") ?? false : false
            let lossNeedsConsent = (known || hasState || pending) && (identity == nil || previous != nil)
            let canUpdateQuestion: Bool
            switch control.question {
            case nil, .largeDelete: canUpdateQuestion = true
            case .zoneRemoved(.deleted): canUpdateQuestion = loss != .deleted
            default: canUpdateQuestion = false
            }
            let ask = lossNeedsConsent && canUpdateQuestion
            guard previous != observed || (identity == nil && ask) else { return generation }
            if ask { try control.setQuestion(.zoneRemoved(loss)) }
            try control.clearFetch()
            try control.clearSend()
            try tx.db.execute(
                sql: """
                    UPDATE sync_state SET zone_identity = ?, known_zone = MAX(known_zone, ?), state_serialization = NULL,
                        last_sync_at = NULL, newest_server_date = NULL,
                        inventory_zone_identity = CASE WHEN ? IS NULL OR inventory_zone_identity = ?
                            THEN inventory_zone_identity END
                    WHERE account_digest = ? AND environment = ?
                    """, arguments: [observed, observed != nil, observed, observed] + partition)
            // Consent can precede creation of the replacement zone.
            if let observed, !ask, control.question == nil {
                try tx.requeueOpaquePayloads(in: partition + [observed], includeCurrent: false)
            }
            try tx.db.execute(
                sql: """
                    UPDATE sync_control SET account_generation = account_generation + 1,
                        fetch_ready = 0 WHERE singleton = 1
                    """)
            return try SyncControl(tx.db).generation
        }
    }

    public func zoneIdentity(generation: SyncGeneration) async throws(KnotError) -> UUID? {
        try await read { control in
            _ = try control.checked(generation)
            guard control.signedIn, let stored: String = try control.state()?["zone_identity"] else { return nil }
            return UUID(uuidString: stored)
        }
    }

    /// Engine state is opaque to the store and is read only for the active partition.
    public func engineState(generation: SyncGeneration) async throws(KnotError) -> Data? {
        try await read { control in
            _ = try control.checked(generation)
            guard control.signedIn else { return nil }
            return try notes.database.syncPrivacy.open(control.state()?["state_serialization"])
        }
    }

    public func saveEngineState(_ state: Data, generation: SyncGeneration) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.signedIn, let partition = control.partition else { throw KnotError.cancelled }
            try tx.db.execute(
                sql: "UPDATE sync_state SET state_serialization = ? WHERE account_digest = ? AND environment = ?",
                arguments: [try tx.store.syncPrivacy.seal(state)] + partition)
        }
    }

    public func question() async throws(KnotError) -> SyncQuestion? { try await read { $0.question } }

    public func setQuestion(_ question: SyncQuestion, generation: SyncGeneration) async throws(KnotError) {
        try await write { _, control in
            _ = try control.checked(generation)
            guard control.question == nil else { return }
            try control.setQuestion(question)
        }
    }

    public func answer(
        _ question: SyncQuestion, _ answer: SyncAnswer, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.question == question, answer == .upload, control.signedIn else { return }
            var fetched = false
            if case .largeDelete = question, let fetchID = control.fetchID, let zone = try control.activeZone() {
                fetched = !SyncControl.requiresInventory(try control.state())
                // A hard deletion invalidates the change tag. A required inventory
                // still needs the rest of the server evidence to establish absence.
                let resetEvidence =
                    fetched
                    ? """
                    , synced_digest = NULL, synced_text_digest = NULL, synced_deleted_at = NULL,
                    synced_version = NULL, held_live_digest = NULL,
                    server_modified_at = NULL, server_deleted_at = NULL,
                    opaque_fields_floor = COALESCE(opaque_fields_floor,
                        CASE WHEN opaque_fields IS NOT NULL THEN server_modified_at END)
                    """
                    : ""
                try tx.db.execute(
                    sql: """
                        UPDATE sync_record SET system_fields = NULL\(resetEvidence)
                        WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                            AND remote_deleted = 0
                            AND (record_type, record_id) IN (
                                SELECT record_type, record_id FROM sync_held WHERE fetch_id = ? AND hard = 1)
                        """, arguments: zone + [fetchID])
                try tx.db.execute(
                    sql: """
                        INSERT INTO sync_record (account_digest, environment, zone_identity, record_type, record_id,
                            keep_local, declined_delete_at)
                        SELECT ?, ?, ?, record_type, record_id, (? OR hard = 0), server_date
                        FROM sync_held WHERE fetch_id = ? AND record_type != ?
                        ON CONFLICT (account_digest, environment, zone_identity, record_type, record_id)
                        DO UPDATE SET keep_local = MAX(sync_record.keep_local, excluded.keep_local),
                            declined_delete_at = MAX(COALESCE(sync_record.declined_delete_at, excluded.declined_delete_at),
                                excluded.declined_delete_at)
                        WHERE sync_record.remote_deleted = 0 OR sync_record.held_live_digest IS NOT NULL
                        """, arguments: zone + [fetched, fetchID, SyncMerge.opaqueDeletionKind])
                try tx.clearHeldOpaqueArchives(in: zone, fetchID: fetchID)
            }
            try control.clearFetch()
            try control.setQuestion(nil)
            try tx.db.execute(
                sql: "UPDATE sync_control SET fetch_ready = ? WHERE singleton = 1", arguments: [fetched])
            try tx.requeueRetainedRecords()
            if let zone = try control.activeZone() {
                try tx.requeueOpaquePayloads(in: zone, includeCurrent: true)
            }
        }
    }

    /// Requests an inventory after a long absence. The adapter supplies the time only to
    /// decide whether a full fetch is due. Tombstone age never uses this clock.
    public func needsInventory(at now: Date, generation: SyncGeneration) async throws(KnotError) -> Bool {
        try await read { control in
            _ = try control.checked(generation)
            let state = try control.state()
            if SyncControl.requiresInventory(state) { return true }
            guard let last: Double = state?["last_sync_at"] else { return true }
            return now.timeIntervalSinceReferenceDate - last >= 30 * 86_400
        }
    }

    public func diagnostics() async throws(KnotError) -> SyncDiagnostics {
        try await read { control in
            let db = control.db
            let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM change_log") ?? 0
            var synced = 0
            var oversized = 0
            if let zone = try control.activeZone() {
                synced =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT COUNT(*) FROM sync_record WHERE account_digest = ? AND environment = ?
                                AND zone_identity = ? AND synced_digest IS NOT NULL AND remote_deleted = 0
                            """, arguments: zone) ?? 0
                synced +=
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT COUNT(*) FROM sync_opaque_record
                            WHERE \(StoreTransaction.opaqueZonePredicate) AND server_date IS NOT NULL
                            """, arguments: zone) ?? 0
                oversized =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT COUNT(*) FROM sync_record AS r JOIN change_log AS c
                                ON c.record_type = r.record_type AND c.record_id = r.record_id
                            WHERE r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                                AND c.version = r.oversize_version
                            """, arguments: zone) ?? 0
            }
            let last: Double? = try control.state()?["last_sync_at"]
            return SyncDiagnostics(
                pending: pending, synced: synced, lastSyncAt: last.map(Date.init(stored:)), recordTooLarge: oversized)
        }
    }
}
