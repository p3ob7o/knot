import Foundation
import GRDB
import KnotCore

/// Keep the original server value beside the merged segment. Only the original can
/// establish what the server has, while the merged segment can wait for its destination.
struct StagedSegment: Codable {
    let server: SyncFetchedRecord
    var segment: Segment
    var copies: [Segment]
    let baseText: Data?
    let baseDeletedAt: Date?
}

extension SyncMerge {
    mutating func apply(_ record: SyncFetchedRecord) throws {
        let value = record.value.wireValue
        let key = value.key
        guard try !tx.isPurged(key) else { return }
        let base = try tx.evidence(key, zone: zone)
        if let modified: Double = base?["server_modified_at"], modified > record.serverDate.stored { return }
        let digest = try value.digest()
        let baseDigest: Data? = base?["synced_digest"]
        let baseFields = try tx.store.syncPrivacy.open(base?["system_fields"])
        let baseOpaque = try tx.store.syncPrivacy.openOpaqueFields(base?["opaque_fields"])
        let syncedDeletedAt = Stored.date(base?["synced_deleted_at"])
        if value.deletedAt == nil {
            try supersedeHeld(key, with: record.serverDate)
        } else if let deleted = value.deletedAt {
            if declinesReplay(base, at: record.serverDate) { return }
            let local = try tx.syncValue(key)
            if let localDate = local?.deletedAt, localDate <= deleted {
                try tx.markServerDelete(key, at: localDate, serverDate: record.serverDate, zone: zone)
            } else if case .note(var live) = value {
                let archived = try tx.store.syncPrivacy.seal(SyncCoding.encode(record))
                try hold(key, at: deleted, serverDate: record.serverDate, hard: false, softRecord: archived)
                // Preserve the server's change tag for an explicit keep-local answer.
                // Record the live form separately for inventory reconciliation.
                // A local note with no changes that would survive a merge is also a baseline.
                live.deletedAt = nil
                let liveDigest: Data
                if case .note(let note)? = local, note.deletedAt == nil,
                    !Self.prefersTitle(note, over: live), earliest(note.closedAt, live.closedAt) == live.closedAt
                {
                    liveDigest = try SyncValue.note(note).digest()
                } else {
                    liveDigest = try SyncValue.note(live).digest()
                }
                try db.execute(
                    sql: """
                        INSERT INTO sync_record (account_digest, environment, zone_identity, record_type, record_id,
                            system_fields, opaque_fields, opaque_fields_floor, server_modified_at, held_live_digest)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT (account_digest, environment, zone_identity, record_type, record_id) DO UPDATE SET
                            system_fields = excluded.system_fields,
                            opaque_fields = CASE WHEN excluded.server_modified_at <= sync_record.opaque_fields_floor
                                THEN sync_record.opaque_fields ELSE excluded.opaque_fields END,
                            opaque_fields_floor = CASE WHEN excluded.server_modified_at <= sync_record.opaque_fields_floor
                                THEN sync_record.opaque_fields_floor ELSE excluded.opaque_fields_floor END,
                            keep_local_at = CASE WHEN sync_record.declined_delete_at >= excluded.server_modified_at
                                THEN sync_record.keep_local_at END,
                            declined_delete_at = CASE WHEN sync_record.declined_delete_at >= excluded.server_modified_at
                                THEN sync_record.declined_delete_at END,
                            server_modified_at = excluded.server_modified_at, held_live_digest = excluded.held_live_digest
                        """,
                    arguments: zone + [
                        key.kind.rawValue, key.id,
                        try tx.store.syncPrivacy.seal(record.systemFields),
                        try tx.store.syncPrivacy.sealOpaqueFields(record.opaqueFields),
                        record.opaqueFields == nil ? record.serverDate.stored : nil, record.serverDate.stored,
                        liveDigest,
                    ])
                return
            }
        }
        if digest == baseDigest, baseFields == record.systemFields, baseOpaque == record.opaqueFields,
            let modified: Double = base?["server_modified_at"], modified >= record.serverDate.stored
        {
            return
        }

        var merged: SyncValue
        switch value {
        case .note(let incoming):
            merged = .note(try applyNote(incoming, syncedDeletedAt: syncedDeletedAt))
            try settleOrphans(parent: incoming.id)
        case .segment(let incoming, let upload):
            let local = try tx.segment(incoming.id)
            if local?.state.isCapturing == true { return }
            let baseText: Data? = base?["synced_text_digest"]
            var stage = try mergeStagedSegment(
                incoming, record: record, baseText: baseText, baseDeletedAt: syncedDeletedAt)
            if let result = try applySegment(&stage, local: local, upload: upload, settleMissing: false) {
                merged = result
            } else {
                merged = value
            }
        case .setting(let setting, let value):
            guard setting.scope == .synced else { return }
            // A setting changed on this device while offline remains pending.
            if try tx.queuedVersion(key) != nil, let local = try tx.syncValue(key), local != record.value {
                merged = local
            } else {
                try db.execute(
                    sql: """
                            INSERT INTO setting (key, value) VALUES (?, ?)
                            ON CONFLICT (key) DO UPDATE SET value = excluded.value
                            WHERE setting.value != excluded.value
                        """, arguments: [setting.rawValue, value])
                settingsChanged = settingsChanged || db.changesCount != 0
                merged = .setting(setting, value: value)
            }
        case .asset(let incoming):
            guard try tx.segment(incoming.segmentID) != nil, try !tx.isRetired(incoming.id) else { return }
            if let local = try tx.asset(incoming.id), local.availability == .local {
                merged = .asset(local)
            } else {
                try tx.put(incoming)
                merged = .asset(incoming)
            }
        }
        if try merged.digest() != digest { queued.insert(key) }
        try storeEvidence(record, key: key, digest: digest)
    }

    func storeEvidence(_ record: SyncFetchedRecord, key: SyncRecordKey, digest: Data) throws {
        try tx.storeEvidence(
            key, zone: zone, fields: record.systemFields, digest: digest, text: record.value.textDigest,
            opaque: record.opaqueFields, serverDate: record.serverDate, softDeletedAt: record.value.deletedAt)
    }

    mutating func applyNote(_ incoming: Note, syncedDeletedAt: Date?) throws -> Note {
        let local = try tx.note(incoming.id)
        var merged = incoming
        merged.deletedAt = local?.deletedAt
        if incoming.deletedAt == nil, merged.deletedAt == syncedDeletedAt {
            merged.deletedAt = nil
        }
        if let local {
            merged.lastCaptureEndedAt = local.lastCaptureEndedAt
            merged.revision = local.revision
            merged.updatedAt = local.updatedAt
            if Self.prefersTitle(local, over: incoming), let at = local.titleEditedAt {
                try merged.setTitle(local.title, origin: local.titleOrigin, at: at)
            }
            merged.closedAt = earliest(local.closedAt, incoming.closedAt)
        }
        if merged != local {
            try tx.put(merged)
            touched.insert(incoming.id)
        }
        try db.execute(
            sql: "UPDATE note SET sendable = 1 WHERE id = ? AND sendable = 0", arguments: [incoming.id.description])
        if incoming.deletedAt == nil, local?.deletedAt != nil, merged.deletedAt == nil {
            try tx.clearServerDelete(SyncRecordKey(.note, incoming.id.description))
        }
        // The staged delete must not cause a merge echo merely because it has not settled.
        if merged.deletedAt == nil || (incoming.deletedAt.map { $0 < (merged.deletedAt ?? $0) } ?? false) {
            merged.deletedAt = incoming.deletedAt
        }
        return merged
    }

    static func prefersTitle(_ lhs: Note, over rhs: Note) -> Bool {
        if (lhs.titleOrigin == .user) != (rhs.titleOrigin == .user) { return lhs.titleOrigin == .user }
        if lhs.titleEditedAt != rhs.titleEditedAt {
            return (lhs.titleEditedAt ?? .distantPast) > (rhs.titleEditedAt ?? .distantPast)
        }
        return (rhs.title ?? "").utf8.lexicographicallyPrecedes((lhs.title ?? "").utf8)
    }

    private mutating func mergeStagedSegment(
        _ incoming: Segment, record: SyncFetchedRecord, baseText: Data?, baseDeletedAt: Date?
    ) throws -> StagedSegment {
        let sealed = try Data.fetchOne(
            db,
            sql: """
                SELECT payload FROM sync_orphan WHERE account_digest = ? AND environment = ?
                    AND zone_identity = ? AND record_id = ?
                """, arguments: zone + [incoming.id.description])
        guard let payload = try tx.store.syncPrivacy.open(sealed) else {
            return StagedSegment(
                server: record, segment: incoming, copies: [], baseText: baseText, baseDeletedAt: baseDeletedAt)
        }
        let waiting = try JSONDecoder().decode(StagedSegment.self, from: payload)
        var merged = incoming
        if Self.prefersPlacement(waiting.segment, over: incoming) {
            merged.noteID = waiting.segment.noteID
            merged.noteGeneration = waiting.segment.noteGeneration
        }
        var copies = waiting.copies
        if let copy = try mergeText(
            waiting.segment, incoming: incoming, baseText: waiting.server.value.textDigest, into: &merged)
        {
            copies.append(copy)
        }
        return StagedSegment(
            server: record, segment: merged, copies: copies,
            baseText: waiting.baseText, baseDeletedAt: waiting.baseDeletedAt)
    }

    mutating func applySegment(
        _ stage: inout StagedSegment, local: Segment?, upload: AssetUpload?, settleMissing: Bool
    ) throws -> SyncValue? {
        let incoming = stage.segment
        var merged = incoming
        if let local {
            guard !local.state.isCapturing else { return nil }
            if Self.prefersPlacement(local, over: incoming) {
                merged.noteID = local.noteID
                merged.noteGeneration = local.noteGeneration
            }
            merged.arrivedAt = local.arrivedAt
            merged.revision = local.revision
            if incoming.deletedAt != nil || local.deletedAt != stage.baseDeletedAt {
                merged.deletedAt = earliest(local.deletedAt, incoming.deletedAt)
            }
        }
        if let original = incoming.conflictOf, let lead = try tx.segment(original) {
            merged.noteID = lead.noteID
            merged.noteGeneration = max(merged.noteGeneration, lead.noteGeneration)
        }
        guard let target = try destination(for: merged, settleMissing: settleMissing) else {
            try db.execute(
                sql: """
                    INSERT INTO sync_orphan (account_digest, environment, zone_identity, record_id, note_id, payload, server_date)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (account_digest, environment, zone_identity, record_id) DO UPDATE SET
                        note_id = excluded.note_id, payload = excluded.payload, server_date = excluded.server_date
                    """,
                arguments: zone + [
                    incoming.id.description, merged.noteID.description,
                    try tx.store.syncPrivacy.seal(SyncCoding.encode(stage)),
                    stage.server.serverDate.stored,
                ])
            return nil
        }
        if target != merged.noteID {
            merged.noteID = target
            guard merged.noteGeneration < Int.max else { throw KnotError.unexpected }
            merged.noteGeneration += 1
        }
        try removeOrphan(merged.id)
        if let local {
            if let copy = try mergeText(local, incoming: incoming, baseText: stage.baseText, into: &merged) {
                stage.copies.append(copy)
            }
            if merged.text != local.text || merged.textOrigin != local.textOrigin { merged.revision += 1 }
        }
        if let asset = merged.assetID, try tx.isRetired(asset) { merged.assetID = nil }
        if let previous = local?.assetID, merged.assetID == nil {
            try tx.setPeaks(nil, of: merged.id)
            if try !tx.namesAsset(previous, besides: merged.id) {
                let kind = try tx.asset(previous)?.kind ?? (merged.kind == .voice ? .audio : nil)
                try tx.removeAsset(previous)
                try tx.retireAsset(previous)
                if let kind, !kind.isUnknown {
                    try db.execute(
                        sql: "UPDATE retired_asset SET pending_file_kind = ? WHERE id = ?",
                        arguments: [kind.rawValue, previous.description])
                    retiredFile = true
                }
            }
        }
        if merged != local {
            try tx.put(merged)
            if let local,
                local.processingOwner != merged.processingOwner || local.ownerGeneration != merged.ownerGeneration
            {
                try tx.supersedeJobs(for: merged)
            }
            touched.insert(merged.noteID)
            if let local, local.noteID != merged.noteID {
                touched.insert(local.noteID)
                try dropInvalidTitle(in: local.noteID)
            }
        }
        for var copy in stage.copies where try !tx.exists(copy.id) {
            copy.noteID = merged.noteID
            copy.noteGeneration = merged.noteGeneration
            try tx.put(copy)
            queued.insert(SyncRecordKey(.segment, copy.id.description))
            touched.insert(copy.noteID)
        }
        if merged.conflictOf == nil { try carryCopies(of: merged) }
        if local?.deletedAt != nil, merged.deletedAt == nil {
            try tx.clearServerDelete(SyncRecordKey(.segment, merged.id.description))
        }
        if let deleted = merged.deletedAt, incoming.deletedAt != nil {
            try tx.markServerDelete(
                SyncRecordKey(.segment, merged.id.description), at: deleted,
                serverDate: stage.server.serverDate, zone: zone)
        }
        let effectiveUpload = try tx.mergeAssetUpload(upload, for: merged)
        return .segment(merged, assetUpload: effectiveUpload)
    }

    func removeOrphan(_ id: SegmentID) throws {
        try db.execute(
            sql: """
                DELETE FROM sync_orphan WHERE account_digest = ? AND environment = ?
                    AND zone_identity = ? AND record_id = ?
                """, arguments: zone + [id.description])
    }

    static func prefersPlacement(_ local: Segment, over remote: Segment) -> Bool {
        if local.noteGeneration != remote.noteGeneration { return local.noteGeneration > remote.noteGeneration }
        if local.noteID.isDerived != remote.noteID.isDerived { return !local.noteID.isDerived }
        return local.noteID > remote.noteID
    }

    func mergeText(
        _ local: Segment, incoming: Segment, baseText: Data?, into merged: inout Segment
    ) throws -> Segment? {
        var conflict: Segment?
        let localDigest = SyncValue.segment(local, assetUpload: nil).textDigest
        let remoteDigest = SyncValue.segment(incoming, assetUpload: nil).textDigest
        let localChanged = localDigest != baseText
        let remoteChanged = remoteDigest != baseText
        let localOwnerWins =
            local.ownerGeneration > incoming.ownerGeneration
            || (local.ownerGeneration == incoming.ownerGeneration && Self.ownerIsGreater(local, than: incoming))
        if localOwnerWins {
            merged.processingOwner = local.processingOwner
            merged.ownerGeneration = local.ownerGeneration
            merged.state = local.state
        }
        if local.text != incoming.text, local.textOrigin == .edited, incoming.textOrigin == .edited,
            localChanged, remoteChanged
        {
            let id = SegmentID.conflictCopy(
                of: local.id, losingDevice: tx.store.deviceID, losingRevision: local.revision)
            if try !tx.exists(id) {
                let copy = try Segment(
                    id: id, noteID: merged.noteID, kind: .typed, noteGeneration: merged.noteGeneration,
                    origin: local.origin,
                    startedAt: local.startedAt, endedAt: local.endedAt, text: local.text, textOrigin: .edited,
                    state: .typed(.ready), conflictOf: local.id, deletedAt: merged.deletedAt)
                conflict = copy
            }
        } else if (local.textOrigin == .edited && incoming.textOrigin == .edited && localChanged && !remoteChanged)
            || Self.prefersMachineText(local, over: incoming, localOwnerWins: localOwnerWins)
        {
            try merged.replaceText(local.text, origin: local.textOrigin)
            merged.cleanup = local.cleanup
            merged.transcription = local.transcription
            merged.recognition = local.recognition
        }
        if let raw = local.rawTranscript,
            merged.rawTranscript == nil || raw.utf8.starts(with: (merged.rawTranscript ?? "").utf8)
        {
            let prefix = merged.rawTranscript ?? ""
            if raw != prefix {
                // The domain appends runs separated by a space. Use its initializer's exact
                // raw value when the incoming prefix already ends at a run boundary.
                merged = try Self.withRaw(raw, source: merged)
            }
        }
        return conflict
    }

    static func ownerIsGreater(_ lhs: Segment, than rhs: Segment) -> Bool {
        guard let left = lhs.processingOwner else { return false }
        return rhs.processingOwner.map { left > $0 } ?? true
    }

    static func prefersMachineText(_ local: Segment, over incoming: Segment, localOwnerWins: Bool) -> Bool {
        if local.textOrigin == .edited { return incoming.textOrigin != .edited }
        if incoming.textOrigin == .edited { return false }
        let ownersDiffer =
            local.ownerGeneration != incoming.ownerGeneration || local.processingOwner != incoming.processingOwner
        if ownersDiffer { return localOwnerWins }
        if (local.textOrigin == .cleaned) != (incoming.textOrigin == .cleaned) { return local.textOrigin == .cleaned }
        return incoming.text.utf8.lexicographicallyPrecedes(local.text.utf8)
    }

    private static func withRaw(_ raw: String, source: Segment) throws -> Segment {
        var result = try Segment(
            id: source.id, noteID: source.noteID, kind: source.kind, noteGeneration: source.noteGeneration,
            origin: source.origin, startedAt: source.startedAt, endedAt: source.endedAt, text: source.text,
            textOrigin: source.textOrigin, rawTranscript: raw, transcription: source.transcription,
            cleanup: source.cleanup, processingOwner: source.processingOwner, ownerGeneration: source.ownerGeneration,
            arrivedAt: source.arrivedAt, state: source.state, assetID: source.assetID, duration: source.duration,
            conflictOf: source.conflictOf, deletedAt: source.deletedAt, revision: source.revision,
            piece: source.piece, pieceOf: source.pieceOf)
        result.recognition = source.recognition
        result.recordingEnding = source.recordingEnding
        return result
    }

    mutating func dropInvalidTitle(in id: NoteID) throws {
        guard var note = try tx.note(id), note.titleOrigin == .generated, let title = note.title,
            try !TitleRule.fits(title, noteTexts: tx.liveTexts(of: id))
        else { return }
        try note.setTitle(nil, origin: .none, at: tx.now())
        try tx.put(note)
        queued.insert(SyncRecordKey(.note, id.description))
    }
}

private func earliest(_ left: Date?, _ right: Date?) -> Date? {
    guard let left else { return right }
    guard let right else { return left }
    return min(left, right)
}

extension StoreTransaction {
    func isPurged(_ key: SyncRecordKey) throws -> Bool {
        guard key.kind == .note || key.kind == .segment else { return false }
        return try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM tombstone WHERE id = ? AND kind = ?)",
            arguments: [key.id, key.kind.rawValue]) ?? false
    }

    func mergeAssetUpload(_ upload: AssetUpload?, for segment: Segment) throws -> AssetUpload? {
        if let id = segment.assetID, var asset = try asset(id) {
            if upload == .published, asset.upload != .published {
                asset.upload = .published
                try put(asset)
            }
            return asset.upload
        }
        try db.execute(
            sql: "UPDATE segment SET sync_asset_upload = ? WHERE id = ? AND sync_asset_upload IS NOT ?",
            arguments: [upload?.rawValue, segment.id.description, upload?.rawValue])
        return upload
    }

    func clearServerDelete(_ key: SyncRecordKey) throws {
        try db.execute(
            sql: "DELETE FROM sync_delete_clock WHERE record_type = ? AND record_id = ?",
            arguments: [key.kind.rawValue, key.id])
    }

    func markServerDelete(
        _ key: SyncRecordKey, at date: Date, serverDate: Date, zone: StatementArguments
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO sync_delete_clock (
                    account_digest, environment, zone_identity, deleted_at, server_date, record_type, record_id)
                SELECT account_digest, environment, zone_identity, ?, ?, ?, ? FROM sync_state
                WHERE account_digest = ? AND environment = ? AND zone_identity = ?
                ON CONFLICT (record_type, record_id) DO UPDATE SET
                    account_digest = excluded.account_digest, environment = excluded.environment,
                    zone_identity = excluded.zone_identity, deleted_at = excluded.deleted_at,
                    server_date = CASE WHEN sync_delete_clock.account_digest = excluded.account_digest
                        AND sync_delete_clock.environment = excluded.environment
                        AND sync_delete_clock.zone_identity = excluded.zone_identity
                        AND sync_delete_clock.deleted_at = excluded.deleted_at
                        THEN MIN(sync_delete_clock.server_date, excluded.server_date) ELSE excluded.server_date END
                """, arguments: [date.stored, serverDate.stored, key.kind.rawValue, key.id] + zone)
    }
}
