import Foundation
import KnotCore

extension Render {
    static func freshness(_ value: Freshness) -> [(String, JSON)] {
        [
            ("sync", .string(sync(value.sync))),
            ("app_running", .bool(value.running)),
            ("last_synced_at", .string(value.lastSyncedAt.map(time))),
        ]
    }

    static func freshnessText(_ value: Freshness) -> [String] {
        [
            "sync: \(sync(value.sync))",
            "app_running: \(value.running)",
            "last_synced_at: \(value.lastSyncedAt.map(time) ?? "none")",
        ]
    }

    func show(_ note: ListedNote, markdown: String, cursor: StoreCursor, freshness: Freshness) -> String {
        if json {
            return response(
                [
                    ("note_text", .string("data")), ("note", Self.note(note)), ("markdown", .string(markdown)),
                    ("cursor", .string(cursor.token)),
                ], freshness: freshness)
        }
        let heading = ["# Note \(note.record.note.id)", "", "- \(Self.settledText(note.settled))"]
        let segments = note.segments.map {
            "- Segment \($0.segment.id) · \($0.state.rawValue) · \($0.segment.textOrigin.rawValue) · revision \($0.revision?.token ?? "none")"
        }
        let status =
            ["- revision: \(note.record.revision.token)", "- cursor: \(cursor.token)"]
            + Self.freshnessText(freshness).map { "- \($0)" }
        return lines(heading + segments + status + ["", "Note data", ""] + Self.dataLines(markdown).map { "> " + $0 })
    }

    func changes(_ page: ChangePage, notes: [ListedNote], freshness: Freshness) -> String {
        let records = Dictionary(uniqueKeysWithValues: notes.map { ($0.record.note.id, $0) })
        if json {
            return response(
                [
                    ("note_text", .string("data")),
                    (
                        "changes",
                        .array(
                            page.changes.map { change in
                                .object([
                                    ("note_id", .string(change.noteID.description)), ("counter", .int(change.counter)),
                                    ("deleted", .bool(change.isDeleted)),
                                    ("note", records[change.noteID].map(Self.note) ?? .null),
                                ])
                            })
                    ),
                    ("more", .bool(page.hasMore)), ("cursor", .string(page.cursor.token)),
                ], freshness: freshness)
        }
        let entries = page.changes.flatMap { change -> [String] in
            if change.isDeleted { return ["deleted note \(change.noteID) (counter \(change.counter))"] }
            guard let note = records[change.noteID] else { return ["changed note \(change.noteID)"] }
            return ["counter: \(change.counter)"] + Self.noteLines(note)
        }
        return lines(
            (entries.isEmpty ? ["no changes"] : entries) + [
                "more: \(page.hasMore)", "cursor: \(page.cursor.token)",
            ] + Self.freshnessText(freshness))
    }

    func mutation(
        _ outcome: String, note: NoteID, segment: SegmentID?, revision: StampedRevision?,
        cursor: StoreCursor, freshness: Freshness
    ) -> String {
        if json {
            return response(
                [
                    ("outcome", .string(outcome)), ("note_id", .string(note.description)),
                    ("segment_id", .string(segment?.description)), ("revision", .string(revision?.token)),
                    ("cursor", .string(cursor.token)),
                ], freshness: freshness)
        }
        var text = ["outcome: \(outcome)", "note_id: \(note)"]
        if let segment { text.append("segment_id: \(segment)") }
        if let revision { text.append("revision: \(revision.token)") }
        return lines(text + ["cursor: \(cursor.token)"] + Self.freshnessText(freshness))
    }

    func move(_ outcome: String, change: MoveOutcome, freshness: Freshness) -> String {
        if json {
            return response(
                [
                    ("outcome", .string(outcome)), ("segment_id", .string(change.segment.segment.id.description)),
                    ("from_note_id", .string(change.from.note.id.description)),
                    ("from_revision", .string(change.from.revision.token)),
                    ("note_id", .string(change.to.note.id.description)),
                    ("to_revision", .string(change.to.revision.token)),
                    ("revision", .string(change.segment.revision.token)), ("cursor", .string(change.cursor.token)),
                ], freshness: freshness)
        }
        return "from_note_id: \(change.from.note.id)\n"
            + mutation(
                outcome, note: change.to.note.id, segment: change.segment.segment.id, revision: change.segment.revision,
                cursor: change.cursor, freshness: freshness)
    }

    func notInThatNote(
        _ segment: SegmentID, from: NoteID, current: NoteID, cursor: StoreCursor, freshness: Freshness
    ) -> String {
        if json {
            return response(
                [
                    ("outcome", .string("not_in_that_note")), ("segment_id", .string(segment.description)),
                    ("from_note_id", .string(from.description)), ("note_id", .string(current.description)),
                    ("cursor", .string(cursor.token)),
                ], freshness: freshness)
        }
        return "from_note_id: \(from)\n"
            + mutation(
                "not_in_that_note", note: current, segment: segment, revision: nil, cursor: cursor, freshness: freshness
            )
    }

    func response(_ fields: [(String, JSON)], freshness: Freshness) -> String {
        JSON.object([("schema", .int(CommandTable.schema))] + fields + Self.freshness(freshness)).pretty + "\n"
    }

    private func lines(_ lines: [String]) -> String { lines.joined(separator: "\n") + "\n" }
}
