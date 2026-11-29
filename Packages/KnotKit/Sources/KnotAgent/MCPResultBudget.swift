import Foundation
import KnotCore

/// Selects a page before adding the duplicate JSON text block required by older clients.
enum MCPResultBudget {
    static let frameBytes = 512 * 1024
    private static let dataBytes = 96 * 1024

    static func apply(to value: [String: Any], command: Command) throws(Failure) -> [String: Any] {
        var result = value
        let pageCursors = result.removeValue(forKey: "page_cursors") as? [String]
        switch command {
        case CommandTable.list, CommandTable.search:
            let notes = result["notes"] as? [[String: Any]] ?? []
            let page = try fit(notes.map { [$0] }, nestedNotes: false)
            let more = page.count < notes.count || result["more"] as? Bool == true
            result["notes"] = page
            result["more"] = more
            if more, let pageCursors, !page.isEmpty {
                result["next_cursor"] = pageCursors[page.count - 1]
                result.removeValue(forKey: "search_window_exhausted")
            } else {
                result["next_cursor"] = NSNull()
            }
        case CommandTable.changes:
            let changes = result["changes"] as? [[String: Any]] ?? []
            let page = try fit(counterGroups(changes), nestedNotes: true)
            if page.count < changes.count,
                let original = (result["cursor"] as? String).flatMap(StoreCursor.init(token:)),
                let counter = page.last?["counter"] as? Int64
            {
                // Do not advance past a counter whose entries were left for the next page.
                result["cursor"] =
                    StoreCursor(
                        storeID: original.storeID, generation: original.generation, counter: counter
                    ).token
                result["more"] = true
            }
            result["changes"] = page
            result["next_cursor"] = result["cursor"]
        case CommandTable.show:
            if size(result) > dataBytes, let note = result["note"] as? [String: Any] {
                result["note"] = compact(note, budget: dataBytes / 2)
                if let markdown = result["markdown"] as? String {
                    result["markdown"] = prefix(markdown, bytes: 4 * 1024)
                }
                result["truncated"] = true
            }
        default:
            break
        }
        return result
    }

    private static func counterGroups(_ changes: [[String: Any]]) -> [[[String: Any]]] {
        var groups: [[[String: Any]]] = []
        for change in changes {
            if let index = groups.indices.last,
                groups[index].last?["counter"] as? Int64 == change["counter"] as? Int64
            {
                groups[index].append(change)
            } else {
                groups.append([change])
            }
        }
        return groups
    }

    private static func fit(
        _ groups: [[[String: Any]]], nestedNotes: Bool
    ) throws(Failure) -> [[String: Any]] {
        var page: [[String: Any]] = []
        var remaining = dataBytes
        for group in groups {
            let bytes = size(group)
            if bytes <= remaining {
                page += group
                remaining -= bytes
            } else if page.isEmpty {
                // The first entry must make progress. Changes sharing a counter stay together.
                let allowance = dataBytes / group.count
                page = group.map { entry in
                    guard nestedNotes else { return compact(entry, budget: allowance) }
                    var entry = entry
                    if let note = entry["note"] as? [String: Any] {
                        entry["note"] = compact(note, budget: max(0, allowance - 256))
                    }
                    return entry
                }
                guard size(page) <= dataBytes else { throw Failure(.unexpected) }
                break
            } else {
                break
            }
        }
        return page
    }

    private static func compact(_ note: [String: Any], budget: Int) -> [String: Any] {
        guard size(note) > budget else { return note }
        var clipped = note
        clipped["truncated"] = true
        if let title = note["title"] as? String {
            clipped["title"] = prefix(title, bytes: min(512, budget / 8))
        }
        clipped["segments"] = [[String: Any]]()
        var remaining = budget - size(clipped)
        var segments: [[String: Any]] = []
        for var segment in note["segments"] as? [[String: Any]] ?? [] {
            let bytes = size(segment) + 1
            if bytes > remaining {
                guard let text = segment["text"] as? String else { break }
                segment["text"] = ""
                segment["truncated"] = true
                let overhead = size(segment) + 1
                guard overhead <= remaining else { break }
                // A UTF-8 byte can take up to six bytes in a JSON escape.
                segment["text"] = prefix(text, bytes: (remaining - overhead) / 6)
            }
            segments.append(segment)
            remaining -= size(segment) + 1
        }
        clipped["segments"] = segments
        return clipped
    }

    private static func prefix(_ text: String, bytes: Int) -> String {
        let utf8 = text.utf8
        guard var end = utf8.index(utf8.startIndex, offsetBy: bytes, limitedBy: utf8.endIndex),
            end != utf8.endIndex
        else { return text }
        while utf8[end] & 0xC0 == 0x80 { end = utf8.index(before: end) }
        return String(decoding: utf8[..<end], as: UTF8.self)
    }

    private static func size(_ json: Any) -> Int {
        (try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes]).count) ?? Int.max
    }
}
