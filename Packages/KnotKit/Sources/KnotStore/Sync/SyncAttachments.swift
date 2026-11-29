import Foundation
import GRDB
import KnotCore

extension SyncRepository {
    public func discardUnpublishedAttachment(_ asset: Asset) async throws(KnotError) {
        let database = notes.database
        try await AssetRepository(locations: database.locations, database: database)
            .remove(asset.id, kind: asset.kind, unpublished: true)
    }

    /// Metadata is accepted only for an asset the current Stream still references.
    public func recordAttachment(_ asset: Asset, generation: SyncGeneration) async throws(KnotError) -> Asset {
        try await write { tx, control in
            let zone = try control.attachmentZone(generation)
            guard try tx.segment(asset.segmentID)?.assetID == asset.id, try !tx.isRetired(asset.id) else {
                throw KnotError.syncUnknownItem
            }
            var next = asset
            if let current = try tx.asset(asset.id) {
                guard current.segmentID == asset.segmentID, current.kind == asset.kind,
                    current.byteCount == asset.byteCount, current.sha256 == asset.sha256
                else { throw KnotError.checksumMismatch }
                if current.availability == .local { next.availability = .local }
            }
            next.upload = .published
            let value = SyncValue.asset(next)
            if try tx.evidence(value.key, zone: zone) == nil {
                try tx.storeEvidence(value.key, zone: zone, digest: value.digest(), serverDate: .distantPast)
            }
            if try tx.asset(asset.id) != next { try tx.put(next) }
            return next
        }
    }

    public func markAttachmentMissing(_ asset: Asset, generation: SyncGeneration) async throws(KnotError) {
        try await write { tx, control in
            _ = try control.attachmentZone(generation)
            guard var current = try tx.asset(asset.id), current.availability == .local,
                current.segmentID == asset.segmentID, current.kind == asset.kind, current.sha256 == asset.sha256
            else { return }
            current.availability = .remote
            try tx.put(current)
        }
    }

    /// The segment's change-log row stays pending until its attachment is published.
    public func pendingAttachments(generation: SyncGeneration) async throws(KnotError) -> [Asset] {
        try await read { control in
            let zone = try control.attachmentZone(generation)
            guard control.fetchReady else { throw KnotError.cancelled }
            return try Row.fetchAll(
                control.db,
                sql: """
                    SELECT a.* FROM change_log AS c JOIN segment AS s
                        ON c.record_type = 'segment' AND c.record_id = s.id
                    JOIN asset AS a ON s.asset_id = a.id
                    LEFT JOIN sync_record AS r
                        ON r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                        AND r.record_type = 'asset' AND r.record_id = a.id
                    WHERE a.availability = 'local' AND s.deleted_at IS NULL
                        AND (r.synced_digest IS NULL OR r.system_fields IS NULL)
                    ORDER BY c.version, c.record_id LIMIT 250
                    """, arguments: zone
            ).map(AssetRows.decode)
        }
    }

    /// Persist the handoff before the network call. A crash leaves the segment in
    /// change_log, and the next attempt verifies whether the upload already committed.
    public func beginAttachmentUpload(_ asset: Asset, generation: SyncGeneration) async throws(KnotError) {
        try await write { tx, control in
            let zone = try control.attachmentZone(generation)
            guard var current = try tx.asset(asset.id), current.sha256 == asset.sha256,
                try tx.segment(asset.segmentID)?.assetID == asset.id
            else { throw KnotError.cancelled }
            let value = SyncValue.asset(current)
            // Keep the immutable fingerprint even if the network save commits
            // after cancellation and the local asset row has already been removed.
            try tx.storeEvidence(value.key, zone: zone, opaque: value.digest(), serverDate: .distantPast)
            if current.upload != .uploading {
                current.upload = .uploading
                try tx.put(current)
            }
        }
    }

    /// The record's presence in this partition and the published state commit together.
    /// A concurrent removal leaves the remote upload for the removal pass to delete.
    public func finishAttachmentUpload(
        _ asset: Asset, systemFields: Data, serverDate: Date, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            let zone = try control.attachmentZone(generation)
            let value = SyncValue.asset(asset)
            try tx.storeEvidence(
                value.key, zone: zone, fields: systemFields, digest: value.digest(), serverDate: serverDate)
            if var current = try tx.asset(asset.id), current.sha256 == asset.sha256,
                try tx.segment(asset.segmentID)?.assetID == asset.id
            {
                current.upload = .published
                try tx.put(current)
            }
        }
    }

    public func pendingAttachmentRemovals(
        generation: SyncGeneration, after: AssetID? = nil
    ) async throws(KnotError) -> [AssetID] {
        try await notes.read { tx in
            let control = try SyncControl(tx.db)
            let zone = try control.attachmentZone(generation)
            return try String.fetchAll(
                control.db,
                sql: """
                    SELECT r.record_id FROM sync_record AS r
                    WHERE r.account_digest = ? AND r.environment = ? AND r.zone_identity = ?
                        AND r.record_type = 'asset' AND r.record_id > ?
                        AND NOT EXISTS (SELECT 1 FROM segment AS s WHERE s.asset_id = r.record_id)
                        AND (r.remote_deleted = 0 OR (r.opaque_fields IS NOT NULL AND r.server_deleted_at <= ?))
                    ORDER BY r.record_id LIMIT 250
                    """, arguments: zone + [after?.description ?? "", tx.now().stored]
            ).map { try Stored.id($0) }
        }
    }

    public func isCurrentAttachment(_ id: AssetID, generation: SyncGeneration) async throws(KnotError) -> Bool {
        try await read { control in
            _ = try control.attachmentZone(generation)
            return try Bool.fetchOne(
                control.db,
                sql: """
                    SELECT EXISTS (SELECT 1 FROM asset AS a JOIN segment AS s ON s.asset_id = a.id
                        WHERE a.id = ? AND s.deleted_at IS NULL)
                    """, arguments: [id.description]) ?? false
        }
    }

    /// A pending create could have collided with an unrelated cloud record at the same ID.
    /// Delete only when the metadata matches the locally owned upload.
    public func ownsAttachment(_ metadata: Asset, generation: SyncGeneration) async throws(KnotError) -> Bool {
        try await notes.read { tx in
            let control = try SyncControl(tx.db)
            let zone = try control.attachmentZone(generation)
            let value = SyncValue.asset(metadata)
            guard let row = try tx.evidence(value.key, zone: zone) else { return false }
            let digest: Data? = row["synced_digest"]
            let intent = try tx.store.syncPrivacy.openOpaqueFields(row["opaque_fields"])
            return try (digest ?? intent) == value.digest()
        }
    }

    public func finishAttachmentRemoval(
        _ id: AssetID, cloudRecordMissing: Bool = false, generation: SyncGeneration
    ) async throws(KnotError) {
        try await write { tx, control in
            let zone = try control.attachmentZone(generation)
            let key = SyncRecordKey(.asset, id.description)
            if cloudRecordMissing, let row = try tx.evidence(key, zone: zone),
                (row["opaque_fields"] as Data?) != nil, (row["synced_version"] as Int64?) == nil
            {
                // One delayed recheck covers a create that commits after cancellation.
                // Asset intents never contribute their local clock to Stream retention.
                try tx.db.execute(
                    sql: """
                        UPDATE sync_record SET synced_version = 0, server_deleted_at = ?
                        WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                            AND record_type = 'asset' AND record_id = ?
                        """, arguments: [tx.now().addingTimeInterval(3600).stored] + zone + [id.description])
                return
            }
            try tx.db.execute(
                sql: """
                    DELETE FROM sync_record WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                        AND record_type = 'asset' AND record_id = ?
                    """, arguments: zone + [id.description])
        }
    }
}

extension SyncControl {
    fileprivate func attachmentZone(_ generation: SyncGeneration) throws -> StatementArguments {
        _ = try checked(generation)
        guard question == nil, let zone = try activeZone() else { throw KnotError.cancelled }
        return zone
    }
}

extension StoreTransaction {
    func attachmentNeedsUpload(_ id: AssetID, zone: StatementArguments) throws -> Bool {
        let key = SyncRecordKey(.asset, id.description)
        let prior = try evidence(key, zone: zone)
        return (prior?["synced_digest"] as Data?) == nil || (prior?["system_fields"] as Data?) == nil
    }
}
