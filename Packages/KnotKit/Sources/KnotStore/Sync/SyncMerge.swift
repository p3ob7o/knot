import Foundation
import GRDB
import KnotCore

extension SyncMerge {
    mutating func apply(_ record: SyncFetchedRecord, settlingOrphans: Bool = false) throws {
        let value = record.value.wireValue
        let key = value.key
        guard try !tx.isPurged(key) else { return }
        let base = try tx.evidence(key, zone: zone)
        if let modified: Double = base?["server_modified_at"], modified > record.serverDate.stored { return }
        let digest = try value.digest()
        let baseDigest: Data? = base?["synced_digest"]
        let baseFields: Data? = base?["system_fields"]
        let baseOpaque: Data? = base?["opaque_fields"]
        if digest == baseDigest, baseFields == record.systemFields, baseOpaque == record.opaqueFields { return }

        var merged: SyncValue
        switch value {
        case .note(let incoming):
            merged = .note(try applyNote(incoming, serverDate: record.serverDate, replay: digest == baseDigest))
            try settleOrphans(parent: incoming.id)
        case .segment(let incoming, let upload):
            let baseText: Data? = base?["synced_text_digest"]
            guard
                let result = try applySegment(
                    incoming, upload: upload, baseText: baseText, record: record, settlingOrphans: settlingOrphans)
            else { return }
            merged = result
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
                        """, arguments: [setting.rawValue, value])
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
        try tx.storeEvidence(
            key, zone: zone, fields: record.systemFields, digest: digest, text: value.textDigest,
            opaque: record.opaqueFields, serverDate: record.serverDate)
    }

    mutating func applyNote(_ incoming: Note, serverDate: Date, replay: Bool) throws -> Note {
        let key = SyncRecordKey(.note, incoming.id.description)
        let local = try tx.note(incoming.id)
        if let deleted = incoming.deletedAt, !replay,
            local?.deletedAt == nil || deleted < (local?.deletedAt ?? deleted)
        {
            try hold(key, at: deleted, serverDate: serverDate, hard: false)
        }
        var merged = incoming
        merged.deletedAt = local?.deletedAt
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

    mutating func applySegment(
        _ incoming: Segment, upload: AssetUpload?, baseText: Data?, record: SyncFetchedRecord, settlingOrphans: Bool
    ) throws -> SyncValue? {
        let local = try tx.segment(incoming.id)
        var merged = incoming
        if let local {
            // An in-progress local capture is owned by the ledger.
            guard !local.state.isCapturing else { return nil }
            if Self.prefersPlacement(local, over: incoming) {
                merged.noteID = local.noteID
                merged.noteGeneration = local.noteGeneration
            }
            merged.arrivedAt = local.arrivedAt
            merged.revision = local.revision
            merged.deletedAt = earliest(local.deletedAt, incoming.deletedAt)
        }
        if let original = incoming.conflictOf, let lead = try tx.segment(original) {
            merged.noteID = lead.noteID
            merged.noteGeneration = max(merged.noteGeneration, lead.noteGeneration)
        }
        guard let target = try destination(for: merged, settleMissing: settlingOrphans) else {
            try db.execute(
                sql: """
                    INSERT INTO sync_orphan (account_id, environment, zone_identity, record_id, note_id, payload, server_date)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (account_id, environment, zone_identity, record_id) DO UPDATE SET
                        note_id = excluded.note_id, payload = excluded.payload, server_date = excluded.server_date
                    WHERE sync_orphan.server_date <= excluded.server_date
                    """,
                arguments: zone + [
                    incoming.id.description, merged.noteID.description, try SyncCoding.encode(record),
                    record.serverDate.stored,
                ])
            return nil
        }
        if target != merged.noteID {
            merged.noteID = target
            guard merged.noteGeneration < Int.max else { throw KnotError.unexpected }
            merged.noteGeneration += 1
        }
        try db.execute(
            sql: """
                DELETE FROM sync_orphan WHERE account_id = ? AND environment = ? AND zone_identity = ? AND record_id = ?
                """, arguments: zone + [merged.id.description])
        if let local {
            try mergeText(local, incoming: incoming, baseText: baseText, into: &merged)
            if merged.text != local.text || merged.textOrigin != local.textOrigin { merged.revision += 1 }
        }
        if merged != local {
            try tx.put(merged)
            touched.insert(merged.noteID)
            if let local, local.noteID != merged.noteID {
                for id in try conflictCopies(of: merged.id) {
                    guard var copy = try tx.segment(Stored.id(id)) else { continue }
                    copy.noteID = merged.noteID
                    copy.noteGeneration = merged.noteGeneration
                    try tx.put(copy)
                    queued.insert(SyncRecordKey(.segment, id))
                }
                touched.insert(local.noteID)
                try dropInvalidTitle(in: local.noteID)
            }
        }
        if let deleted = merged.deletedAt, incoming.deletedAt == deleted {
            try tx.markServerDelete(
                SyncRecordKey(.segment, merged.id.description), at: deleted, serverDate: record.serverDate, zone: zone)
        }
        let effectiveUpload = try tx.mergeAssetUpload(upload, for: merged)
        return .segment(merged, assetUpload: effectiveUpload)
    }

    static func prefersPlacement(_ local: Segment, over remote: Segment) -> Bool {
        if local.noteGeneration != remote.noteGeneration { return local.noteGeneration > remote.noteGeneration }
        if local.noteID.isDerived != remote.noteID.isDerived { return !local.noteID.isDerived }
        return local.noteID > remote.noteID
    }

    mutating func mergeText(_ local: Segment, incoming: Segment, baseText: Data?, into merged: inout Segment) throws {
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
                try tx.put(copy)
                queued.insert(SyncRecordKey(.segment, id.description))
                touched.insert(copy.noteID)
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

    func markServerDelete(
        _ key: SyncRecordKey, at date: Date, serverDate: Date, zone: StatementArguments
    ) throws {
        try db.execute(
            sql: """
                INSERT INTO sync_delete_clock (account_id, environment, deleted_at, server_date, record_type, record_id)
                SELECT account_id, environment, ?, ?, ?, ? FROM sync_state
                WHERE account_id = ? AND environment = ? AND zone_identity = ?
                ON CONFLICT (record_type, record_id) DO UPDATE SET
                    account_id = excluded.account_id, environment = excluded.environment,
                    deleted_at = excluded.deleted_at, server_date = excluded.server_date
                WHERE sync_delete_clock.deleted_at != excluded.deleted_at
                """, arguments: [date.stored, serverDate.stored, key.kind.rawValue, key.id] + zone)
    }
}
