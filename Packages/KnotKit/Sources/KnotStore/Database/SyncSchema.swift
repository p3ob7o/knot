import GRDB
import Synchronization

/// Each pool has one writer. The flag is scoped to that writer's synchronous transaction
/// body and clears even when SQLite interrupts or rolls back the apply.
final class SyncTriggerGate: Sendable {
    private let applying = Mutex(false)

    var isApplying: Bool { applying.withLock { $0 } }

    func duringApply<Value>(_ body: () throws -> Value) rethrows -> Value {
        applying.withLock { $0 = true }
        defer { applying.withLock { $0 = false } }
        return try body()
    }
}

extension StoreSchema {
    static func migrateToVersion4(_ db: Database) throws {
        try db.execute(sql: version4)
    }

    static func migrateToVersion5(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE sync_record ADD COLUMN held_live_digest BLOB")
    }

    static func migrateToVersion7(_ db: Database) throws {
        try db.execute(
            sql: """
                ALTER TABLE sync_state ADD COLUMN requires_inventory INTEGER NOT NULL DEFAULT 0
                    CHECK (requires_inventory IN (0, 1));
                CREATE TABLE sync_opaque_record (
                    account_digest TEXT NOT NULL,
                    environment TEXT NOT NULL,
                    zone_identity TEXT NOT NULL,
                    zone_name TEXT NOT NULL,
                    record_type TEXT NOT NULL,
                    record_id TEXT NOT NULL,
                    payload BLOB NOT NULL CHECK (length(payload) >= 28),
                    system_fields BLOB CHECK (length(system_fields) >= 28),
                    server_date REAL,
                    queue_id TEXT NOT NULL UNIQUE,
                    seen_fetch TEXT,
                    CHECK (server_date IS NOT NULL OR system_fields IS NULL),
                    PRIMARY KEY (account_digest, environment, zone_identity, zone_name, record_type, record_id),
                    FOREIGN KEY (account_digest, environment) REFERENCES sync_state (account_digest, environment)
                ) WITHOUT ROWID;
                CREATE TABLE sync_opaque_tombstone (
                    account_digest TEXT NOT NULL,
                    environment TEXT NOT NULL,
                    zone_identity TEXT NOT NULL,
                    zone_name TEXT NOT NULL,
                    record_type TEXT NOT NULL,
                    record_id TEXT NOT NULL,
                    deleted_at REAL NOT NULL,
                    PRIMARY KEY (account_digest, environment, zone_identity, zone_name, record_type, record_id),
                    FOREIGN KEY (account_digest, environment) REFERENCES sync_state (account_digest, environment)
                ) WITHOUT ROWID;
                CREATE TRIGGER sync_opaque_dequeue AFTER DELETE ON sync_opaque_record BEGIN
                    DELETE FROM change_log WHERE record_type = 'opaque' AND record_id = OLD.queue_id;
                END;
                """)
    }

    private static let version4 = """
        ALTER TABLE store_meta ADD COLUMN install_fingerprint BLOB;
        ALTER TABLE job ADD COLUMN owner_generation INTEGER NOT NULL DEFAULT 0;
        UPDATE job SET owner_generation = (SELECT owner_generation FROM segment WHERE segment.id = job.segment_id);
        CREATE TRIGGER job_owner_generation AFTER INSERT ON job BEGIN
            UPDATE job SET owner_generation = (SELECT owner_generation FROM segment WHERE segment.id = NEW.segment_id)
                WHERE id = NEW.id;
        END;
        ALTER TABLE segment ADD COLUMN sync_asset_upload TEXT;
        ALTER TABLE change_log ADD COLUMN version INTEGER NOT NULL DEFAULT 0;
        CREATE INDEX change_log_send_order ON change_log (version, record_type, record_id);
        CREATE INDEX note_sendable ON note (id) WHERE sendable = 1;
        CREATE INDEX segment_sendable ON segment (id)
            WHERE state NOT IN ('typed.draft', 'voice.recording', 'ink.drawing');

        CREATE TABLE sync_state (
            account_digest TEXT NOT NULL,
            environment TEXT NOT NULL,
            zone_identity TEXT,
            known_zone INTEGER NOT NULL DEFAULT 0 CHECK (known_zone IN (0, 1)),
            state_serialization BLOB,
            last_sync_at REAL,
            newest_server_date REAL,
            PRIMARY KEY (account_digest, environment)
        ) WITHOUT ROWID;
        CREATE TABLE sync_control (
            singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
            account_digest TEXT,
            environment TEXT,
            signed_in INTEGER NOT NULL DEFAULT 0 CHECK (signed_in IN (0, 1)),
            run_generation INTEGER NOT NULL DEFAULT 0,
            account_generation INTEGER NOT NULL DEFAULT 0,
            next_version INTEGER NOT NULL DEFAULT 0,
            question TEXT,
            question_detail TEXT,
            delete_count INTEGER,
            delete_total INTEGER,
            fetch_id TEXT,
            inventory INTEGER NOT NULL DEFAULT 0 CHECK (inventory IN (0, 1)),
            send_id TEXT,
            fetch_ready INTEGER NOT NULL DEFAULT 0 CHECK (fetch_ready IN (0, 1)),
            FOREIGN KEY (account_digest, environment) REFERENCES sync_state (account_digest, environment)
        );
        INSERT INTO sync_control (singleton, question) VALUES (
            1, CASE WHEN (SELECT generation FROM store_meta WHERE singleton = 1) > 0 THEN 'restored_store' END);

        CREATE TABLE sync_record (
            account_digest TEXT NOT NULL,
            environment TEXT NOT NULL,
            zone_identity TEXT NOT NULL,
            record_type TEXT NOT NULL,
            record_id TEXT NOT NULL,
            system_fields BLOB,
            synced_digest BLOB,
            synced_text_digest BLOB,
            synced_deleted_at REAL,
            synced_version INTEGER,
            server_modified_at REAL,
            remote_deleted INTEGER NOT NULL DEFAULT 0 CHECK (remote_deleted IN (0, 1)),
            oversize_version INTEGER,
            server_deleted_at REAL,
            opaque_fields BLOB,
            PRIMARY KEY (account_digest, environment, zone_identity, record_type, record_id),
            FOREIGN KEY (account_digest, environment) REFERENCES sync_state (account_digest, environment)
        ) WITHOUT ROWID;
        CREATE TABLE sync_delete_clock (
            record_type TEXT NOT NULL,
            record_id TEXT NOT NULL,
            account_digest TEXT NOT NULL,
            environment TEXT NOT NULL,
            zone_identity TEXT NOT NULL,
            deleted_at REAL NOT NULL,
            server_date REAL NOT NULL,
            PRIMARY KEY (record_type, record_id),
            FOREIGN KEY (account_digest, environment) REFERENCES sync_state (account_digest, environment)
        ) WITHOUT ROWID;
        CREATE INDEX sync_delete_clock_partition ON sync_delete_clock (account_digest, environment);
        CREATE TABLE sync_seen (
            fetch_id TEXT NOT NULL,
            record_type TEXT NOT NULL,
            record_id TEXT NOT NULL,
            PRIMARY KEY (fetch_id, record_type, record_id)
        ) WITHOUT ROWID;
        CREATE TABLE sync_held (
            fetch_id TEXT NOT NULL,
            record_type TEXT NOT NULL,
            record_id TEXT NOT NULL,
            deleted_at REAL NOT NULL,
            server_date REAL NOT NULL,
            hard INTEGER NOT NULL CHECK (hard IN (0, 1)),
            soft_record BLOB,
            PRIMARY KEY (fetch_id, record_type, record_id)
        ) WITHOUT ROWID;
        CREATE TABLE sync_orphan (
            account_digest TEXT NOT NULL,
            environment TEXT NOT NULL,
            zone_identity TEXT NOT NULL,
            record_id TEXT NOT NULL,
            note_id TEXT NOT NULL,
            payload BLOB NOT NULL,
            server_date REAL NOT NULL,
            PRIMARY KEY (account_digest, environment, zone_identity, record_id),
            FOREIGN KEY (account_digest, environment) REFERENCES sync_state (account_digest, environment)
        ) WITHOUT ROWID;
        CREATE INDEX sync_orphan_parent ON sync_orphan (account_digest, environment, zone_identity, note_id);
        CREATE TABLE sync_handed_out (
            send_id TEXT NOT NULL,
            record_type TEXT NOT NULL,
            record_id TEXT NOT NULL,
            ticket TEXT,
            PRIMARY KEY (send_id, record_type, record_id)
        ) WITHOUT ROWID;

        DROP TRIGGER change_log_note_insert;
        CREATE TRIGGER change_log_note_insert AFTER INSERT ON note WHEN knot_sync_applying() = 0 AND (NEW.sendable = 1) BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'note', NEW.id, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        DROP TRIGGER change_log_note_update;
        CREATE TRIGGER change_log_note_update AFTER UPDATE ON note
        WHEN knot_sync_applying() = 0 AND (NEW.sendable = 1 AND (OLD.sendable IS NOT NEW.sendable
            OR OLD.title IS NOT NEW.title OR OLD.title_origin IS NOT NEW.title_origin
            OR OLD.title_edited_at IS NOT NEW.title_edited_at OR OLD.created_at IS NOT NEW.created_at
            OR OLD.last_capture_ended_at IS NOT NEW.last_capture_ended_at OR OLD.closed_at IS NOT NEW.closed_at
            OR OLD.deleted_at IS NOT NEW.deleted_at)) BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'note', NEW.id, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        DROP TRIGGER change_log_note_delete;
        CREATE TRIGGER change_log_note_delete AFTER DELETE ON note WHEN knot_sync_applying() = 0 AND (OLD.sendable = 1) BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'note', OLD.id, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        DROP TRIGGER change_log_segment_insert;
        CREATE TRIGGER change_log_segment_insert AFTER INSERT ON segment
        WHEN knot_sync_applying() = 0 AND (NEW.state NOT IN ('typed.draft', 'voice.recording', 'ink.drawing')) BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'segment', NEW.id, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        DROP TRIGGER change_log_segment_update;
        CREATE TRIGGER change_log_segment_update AFTER UPDATE ON segment
        WHEN knot_sync_applying() = 0 AND (NEW.state NOT IN ('typed.draft', 'voice.recording', 'ink.drawing') AND (
            OLD.note_id IS NOT NEW.note_id OR OLD.kind IS NOT NEW.kind
            OR OLD.note_generation IS NOT NEW.note_generation OR OLD.origin IS NOT NEW.origin
            OR OLD.started_at IS NOT NEW.started_at OR OLD.ended_at IS NOT NEW.ended_at OR OLD.text IS NOT NEW.text
            OR OLD.text_origin IS NOT NEW.text_origin OR OLD.raw_transcript IS NOT NEW.raw_transcript
            OR OLD.transcription IS NOT NEW.transcription OR OLD.cleanup IS NOT NEW.cleanup
            OR OLD.recognition IS NOT NEW.recognition OR OLD.processing_owner IS NOT NEW.processing_owner
            OR OLD.owner_generation IS NOT NEW.owner_generation OR OLD.state IS NOT NEW.state
            OR OLD.asset_id IS NOT NEW.asset_id OR OLD.duration IS NOT NEW.duration
            OR OLD.conflict_of IS NOT NEW.conflict_of OR OLD.deleted_at IS NOT NEW.deleted_at
            OR OLD.piece IS NOT NEW.piece OR OLD.piece_of IS NOT NEW.piece_of
            OR OLD.recording_peaks IS NOT NEW.recording_peaks
            OR OLD.recording_ending IS NOT NEW.recording_ending)) BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'segment', NEW.id, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        DROP TRIGGER change_log_segment_delete;
        CREATE TRIGGER change_log_segment_delete AFTER DELETE ON segment
        WHEN knot_sync_applying() = 0 AND (OLD.state NOT IN ('typed.draft', 'voice.recording', 'ink.drawing')) BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'segment', OLD.id, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        DROP TRIGGER change_log_setting_insert;
        CREATE TRIGGER change_log_setting_insert AFTER INSERT ON setting WHEN knot_sync_applying() = 0 BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'setting', NEW.key, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        DROP TRIGGER change_log_setting_update;
        CREATE TRIGGER change_log_setting_update AFTER UPDATE ON setting WHEN knot_sync_applying() = 0 AND (OLD.value IS NOT NEW.value) BEGIN
            UPDATE sync_control SET next_version = next_version + 1 WHERE singleton = 1;
            INSERT INTO change_log (record_type, record_id, version)
                SELECT 'setting', NEW.key, next_version FROM sync_control WHERE singleton = 1
                ON CONFLICT (record_type, record_id) DO UPDATE SET version = excluded.version;
        END;
        """
}
