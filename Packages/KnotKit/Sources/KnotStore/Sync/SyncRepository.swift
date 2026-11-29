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
            let previous: String? = control.row["account_id"]
            let previousEnvironment: String? = control.row["environment"]
            guard
                accountID != previous || environment.rawValue != previousEnvironment
                    || (accountID != nil) != control.signedIn
            else { return generation }
            if accountID == nil, !control.signedIn { return generation }

            try control.clearSend()
            try control.clearFetch()
            if let accountID {
                try tx.db.execute(
                    sql: "INSERT OR IGNORE INTO sync_state (account_id, environment) VALUES (?, ?)",
                    arguments: [accountID, environment.rawValue])
            }
            try tx.db.execute(
                sql: """
                    UPDATE sync_control SET account_id = ?, environment = ?, signed_in = ?,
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
                            WHERE account_id = ? AND environment = ?;
                        UPDATE sync_record SET system_fields = NULL WHERE account_id = ? AND environment = ?;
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
            let previous: String? = try control.state()?["zone_identity"]
            let observed = identity?.uuidString
            guard previous != observed else { return generation }
            if let previous {
                let wasSynced =
                    try Bool.fetchOne(
                        tx.db,
                        sql: """
                            SELECT EXISTS (SELECT 1 FROM sync_record WHERE account_id = ? AND environment = ?
                                AND zone_identity = ? AND (synced_digest IS NOT NULL OR remote_deleted = 1))
                            """, arguments: partition + [previous]) ?? false
                switch (wasSynced, control.question) {
                case (true, nil), (true, .largeDelete): try control.setQuestion(.zoneRemoved(loss))
                default: break
                }
            }
            try control.clearFetch()
            try control.clearSend()
            try tx.db.execute(
                sql: """
                    UPDATE sync_state SET zone_identity = ?, state_serialization = NULL,
                        last_sync_at = NULL, newest_server_date = NULL
                    WHERE account_id = ? AND environment = ?
                    """, arguments: [observed] + partition)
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
            return try control.state()?["state_serialization"]
        }
    }

    public func saveEngineState(_ state: Data, generation: SyncGeneration) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.checked(generation)
            guard control.signedIn, let partition = control.partition else { throw KnotError.cancelled }
            try tx.db.execute(
                sql: "UPDATE sync_state SET state_serialization = ? WHERE account_id = ? AND environment = ?",
                arguments: [state] + partition)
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
                try tx.db.execute(
                    sql: """
                        UPDATE sync_record SET system_fields = NULL
                        WHERE account_id = ? AND environment = ? AND zone_identity = ?
                            AND (record_type, record_id) IN (
                                SELECT record_type, record_id FROM sync_held WHERE fetch_id = ? AND hard = 1)
                        """, arguments: zone + [fetchID])
                fetched = true
            }
            try control.clearFetch()
            try control.setQuestion(nil)
            try tx.db.execute(
                sql: "UPDATE sync_control SET fetch_ready = ? WHERE singleton = 1", arguments: [fetched])
            try tx.requeueRetainedRecords()
        }
    }

    /// Requests an inventory after a long absence. The adapter supplies the time only to
    /// decide whether a full fetch is due. Tombstone age never uses this clock.
    public func needsInventory(at now: Date, generation: SyncGeneration) async throws(KnotError) -> Bool {
        try await read { control in
            _ = try control.checked(generation)
            guard let last: Double = try control.state()?["last_sync_at"] else { return true }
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
                            SELECT COUNT(*) FROM sync_record WHERE account_id = ? AND environment = ?
                                AND zone_identity = ? AND synced_digest IS NOT NULL AND remote_deleted = 0
                            """, arguments: zone) ?? 0
                oversized =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT COUNT(*) FROM sync_record AS r JOIN change_log AS c
                                ON c.record_type = r.record_type AND c.record_id = r.record_id
                            WHERE r.account_id = ? AND r.environment = ? AND r.zone_identity = ?
                                AND c.version = r.oversize_version
                            """, arguments: zone) ?? 0
            }
            let last: Double? = try control.state()?["last_sync_at"]
            return SyncDiagnostics(
                pending: pending, synced: synced, lastSyncAt: last.map(Date.init(stored:)), recordTooLarge: oversized)
        }
    }
}
