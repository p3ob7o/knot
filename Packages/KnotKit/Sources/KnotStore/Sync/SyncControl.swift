import Foundation
import GRDB
import KnotCore

/// Only the store resolves a callback's generations to an account and a signing environment.
struct SyncControl {
    let db: Database
    let row: Row

    init(_ db: Database) throws {
        self.db = db
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM sync_control WHERE singleton = 1") else {
            throw KnotError.storeDamaged
        }
        self.row = row
    }

    var generation: SyncGeneration { SyncGeneration(run: row["run_generation"], account: row["account_generation"]) }
    var signedIn: Bool { row["signed_in"] }
    var fetchID: String? { row["fetch_id"] }
    var inventory: Bool { row["inventory"] }
    var sendID: String? { row["send_id"] }
    var fetchReady: Bool { row["fetch_ready"] }

    var partition: StatementArguments? {
        guard let account: String = row["account_digest"], let environment: String = row["environment"] else {
            return nil
        }
        return [account, environment]
    }

    var question: SyncQuestion? {
        switch row["question"] as String? {
        case "signed_out": .signedOut
        case "account_changed": .accountChanged
        case "environment_changed": .environmentChanged
        case "restored_store": .restoredStore
        case "zone_removed": .zoneRemoved(ZoneLoss(rawValue: row["question_detail"] ?? "") ?? .deleted)
        case "large_delete": .largeDelete(notes: row["delete_count"], ofTotal: row["delete_total"])
        case "record_too_large": .recordTooLarge(count: row["delete_count"])
        default: nil
        }
    }

    func setQuestion(_ question: SyncQuestion?) throws {
        let code: String?
        var detail: String?
        var count: Int?
        var total: Int?
        switch question {
        case .signedOut: code = "signed_out"
        case .accountChanged: code = "account_changed"
        case .environmentChanged: code = "environment_changed"
        case .restoredStore: code = "restored_store"
        case .zoneRemoved(let loss):
            code = "zone_removed"
            detail = loss.rawValue
        case .largeDelete(let notes, let ofTotal):
            code = "large_delete"
            count = notes
            total = ofTotal
        case .recordTooLarge(let records):
            code = "record_too_large"
            count = records
        case nil: code = nil
        }
        try db.execute(
            sql: """
                UPDATE sync_control SET question = ?, question_detail = ?, delete_count = ?, delete_total = ?
                WHERE singleton = 1
                """, arguments: [code, detail, count, total])
    }

    func state() throws -> Row? {
        guard let partition else { return nil }
        return try Row.fetchOne(
            db, sql: "SELECT * FROM sync_state WHERE account_digest = ? AND environment = ?", arguments: partition)
    }

    static func requiresInventory(_ state: Row?) -> Bool {
        guard let identity: String = state?["inventory_zone_identity"] else { return false }
        return identity == (state?["zone_identity"] as String?)
    }

    func activeZone() throws -> StatementArguments? {
        guard signedIn, let partition, let zone: String = try state()?["zone_identity"] else { return nil }
        return partition + [zone]
    }

    func clearFetch(includesOpaque: Bool = true) throws {
        if let fetchID {
            try clearSeen(fetchID, includesOpaque: includesOpaque)
            try db.execute(sql: "DELETE FROM sync_held WHERE fetch_id = ?", arguments: [fetchID])
        }
        try db.execute(sql: "UPDATE sync_control SET fetch_id = NULL, inventory = 0 WHERE singleton = 1")
    }

    func clearSeen(_ fetchID: String, includesOpaque: Bool = true) throws {
        try db.execute(sql: "DELETE FROM sync_seen WHERE fetch_id = ?", arguments: [fetchID])
        if includesOpaque, let zone = try activeZone() {
            try db.execute(
                sql: """
                    UPDATE sync_opaque_record SET seen_fetch = NULL
                    WHERE \(StoreTransaction.opaqueZonePredicate) AND seen_fetch = ?
                    """, arguments: zone + [fetchID])
        }
    }

    func clearSend() throws {
        if let sendID { try db.execute(sql: "DELETE FROM sync_handed_out WHERE send_id = ?", arguments: [sendID]) }
        try db.execute(sql: "UPDATE sync_control SET send_id = NULL WHERE singleton = 1")
    }

    func checked(_ generation: SyncGeneration) throws -> Self {
        guard self.generation == generation else { throw KnotError.cancelled }
        return self
    }

    /// Keep synced provenance. A fresh fetch uses it to recognize deleted records and never
    /// treats a replacement zone as an empty inventory of the old one.
    static func resetForRestore(in db: Database) throws {
        let control = try Self(db)
        try control.clearSend()
        try control.clearFetch(includesOpaque: db.tableExists("sync_opaque_record"))
        try db.execute(sql: "DELETE FROM sync_orphan WHERE account_digest IS NOT NULL")
        try db.execute(sql: "UPDATE sync_state SET state_serialization = NULL, last_sync_at = NULL")
        try db.execute(
            sql: """
                UPDATE sync_control SET run_generation = run_generation + 1,
                    account_generation = account_generation + 1, fetch_ready = 0 WHERE singleton = 1
                """)
        try control.setQuestion(.restoredStore)
    }
}
