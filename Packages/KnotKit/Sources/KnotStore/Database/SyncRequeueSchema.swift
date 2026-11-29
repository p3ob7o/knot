import GRDB

extension StoreSchema {
    static func migrateToVersion8(_ db: Database) throws {
        try db.execute(
            sql: """
                ALTER TABLE sync_record ADD COLUMN keep_local_at REAL;
                ALTER TABLE sync_record ADD COLUMN declined_delete_at REAL;
                ALTER TABLE sync_record ADD COLUMN opaque_fields_floor REAL;
                """)
    }
}
