import CoreFoundation
import CryptoKit
import Foundation
import KnotCore

/// The MCP projection of a command row. CLI-only arguments are omitted or translated here.
struct MCPTool {
    let command: Command
    let name: String

    static let all = CommandTable.commands.compactMap { command in
        command.toolName.map { MCPTool(command: command, name: $0) }
    }

    var summary: String {
        switch command {
        case CommandTable.add: return "Captures text in the append window or starts a new note."
        case CommandTable.list: return "Lists recent notes, newest first."
        case CommandTable.show: return "Reads a note and its Markdown."
        default: return command.summary
        }
    }

    var idKey: String? { command.id.map { Self.key($0.name) } }
    var textKey: String? { command.text.map { Self.key($0.name) } }

    private var options: [Option] { command.options.filter { $0.name != "--json" && $0.name != "--new" } }

    var definition: [String: Any] {
        var properties: [String: [String: Any]] = [:]
        var required: [String] = []
        if let idKey, let id = command.id {
            properties[idKey] = ["type": "string", "description": id.summary]
            required.append(idKey)
        }
        if let textKey {
            properties[textKey] = ["type": "string", "description": "The \(textKey) as a literal string."]
            if command != CommandTable.title { required.append(textKey) }
        }
        for option in options {
            var property: [String: Any] = ["type": "string", "description": option.summary]
            switch option.kind {
            case .flag:
                property["type"] = "boolean"
            case .integer(let range):
                property["type"] = "integer"
                property["minimum"] = range.lowerBound
                property["maximum"] = range.upperBound
            default:
                break
            }
            properties[Self.key(option.name)] = property
        }

        var schema: [String: Any] = ["type": "object", "additionalProperties": false]
        switch command {
        case CommandTable.add:
            properties["placement"] = ["type": "string", "enum": ["window", "new_note"]]
            required.append("placement")
        case CommandTable.title:
            schema["oneOf"] = Self.exclusive("text", orTrue: "clear")
        case CommandTable.move:
            schema["oneOf"] = Self.exclusive("from", orTrue: "back")
        case CommandTable.list, CommandTable.search:
            properties["after"] = ["type": "string", "description": "Use next_cursor from an earlier \(name) page."]
        default:
            break
        }
        schema["properties"] = properties
        schema["required"] = required
        return ["name": name, "description": summary, "inputSchema": schema]
    }

    private static func exclusive(_ value: String, orTrue flag: String) -> [[String: Any]] {
        [
            ["required": [value], "properties": [flag: ["enum": [false]]]],
            ["required": [flag], "properties": [flag: ["enum": [true]]], "not": ["required": [value]]],
        ]
    }

    func arguments(_ values: [String: Any]) throws(Failure) -> Arguments {
        let invalid = Failure(.usageInvalidArgument, command: command)
        var remaining = values
        var args = Arguments()
        if let idKey {
            guard let id = remaining.removeValue(forKey: idKey) as? String else { throw invalid }
            args.id = id
        }
        if let textKey, let value = remaining.removeValue(forKey: textKey) {
            guard let text = value as? String else { throw invalid }
            args.text = text
        }
        for option in options {
            guard let value = remaining.removeValue(forKey: Self.key(option.name)) else { continue }
            switch option.kind {
            case .flag:
                guard let number = value as? NSNumber, Self.isBoolean(number) else { throw invalid }
                if number.boolValue { args.flags.insert(option.name) }
            case .integer(let range):
                guard let number = value as? NSNumber, !Self.isBoolean(number),
                    let integer = Int(exactly: number.doubleValue), range.contains(integer)
                else { throw invalid }
                args.integers[option.name] = integer
            default:
                guard let text = value as? String else { throw invalid }
                try args.set(option, to: text, command: command)
            }
        }
        switch command {
        case CommandTable.add:
            switch remaining.removeValue(forKey: "placement") as? String {
            case "window": break
            case "new_note": args.flags.insert("--new")
            default: throw invalid
            }
        case CommandTable.title:
            guard (args.text != nil) != args.flags.contains("--clear") else { throw invalid }
        case CommandTable.move:
            guard (args.from != nil) != args.flags.contains("--back") else { throw invalid }
        case CommandTable.list:
            if let value = remaining.removeValue(forKey: "after") {
                guard let token = value as? String, let page = NoteListCursor(token: token) else { throw invalid }
                args.noteListCursor = page
            }
        case CommandTable.search:
            if let value = remaining.removeValue(forKey: "after") {
                guard let token = value as? String, let page = NoteSearchCursor(token: token) else { throw invalid }
                args.noteSearchCursor = page
            }
        default:
            break
        }
        guard remaining.isEmpty else { throw invalid }
        if command.text != nil, !args.flags.contains("--clear"), args.text == nil {
            throw Failure(.usageMissingText, command: command)
        }
        return args
    }

    static func isBoolean(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }

    private static func key(_ name: String) -> String {
        name.trimmingCharacters(in: CharacterSet(charactersIn: "-<>")).replacing("-", with: "_")
    }
}

/// A stream position paired with a store stamp so a cursor cannot cross stores or restores.
struct NoteListCursor: Equatable {
    let store: StoreCursor
    let position: StreamPosition

    var token: String {
        "\(store.token)/\(position.lastCaptureEndedAt.timeIntervalSinceReferenceDate.bitPattern)/\(position.noteID)"
    }

    init(store: StoreCursor, position: StreamPosition) {
        self.store = store
        self.position = position
    }

    init?(token: String) {
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, let store = StoreCursor(token: String(parts[0])),
            let bits = UInt64(parts[1]), let note = NoteID(String(parts[2]))
        else { return nil }
        let time = Double(bitPattern: bits)
        guard time.isFinite else { return nil }
        self.init(
            store: store,
            position: StreamPosition(lastCaptureEndedAt: Date(timeIntervalSinceReferenceDate: time), noteID: note))
    }
}

/// An offset in a bounded window, tied to the query and a single store counter.
struct NoteSearchCursor: Equatable {
    static let window = 1_000
    let store: StoreCursor
    let queryDigest: String
    let offset: Int

    var token: String { "\(store.token)/\(queryDigest)/\(offset)" }

    static func digest(_ query: String) -> String {
        Data(SHA256.hash(data: Data(query.utf8))).base64EncodedString(
            options: []).replacingOccurrences(of: "/", with: "_")
    }

    init(store: StoreCursor, queryDigest: String, offset: Int) {
        self.store = store
        self.queryDigest = queryDigest
        self.offset = offset
    }

    init?(token: String) {
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, let store = StoreCursor(token: String(parts[0])),
            parts[1].utf8.count == 44, let offset = Int(parts[2]), (1..<Self.window).contains(offset)
        else { return nil }
        self.init(store: store, queryDigest: String(parts[1]), offset: offset)
    }
}
