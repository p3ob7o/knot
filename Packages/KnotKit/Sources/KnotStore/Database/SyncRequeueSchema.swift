import GRDB

extension StoreSchema {
    static func migrateToVersion8(_ db: Database) throws {
        try db.execute(
            sql: """
                    ALTER TABLE sync_record ADD COLUMN keep_local INTEGER NOT NULL DEFAULT 0 CHECK (keep_local IN (0, 1));
                ALTER TABLE sync_record ADD COLUMN opaque_fields_floor REAL
                    CHECK (opaque_fields_floor IS NULL OR opaque_fields IS NOT NULL);
                """)
    }
}
