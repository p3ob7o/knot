#if os(macOS)
    import Darwin
    import Foundation
    import KnotCore
    import KnotStore
    import KnotTestSupport
    import Testing

    private typealias Object = [String: Any]

    /// A live client with a deadline on each reply and on EOF, including when the server hangs.
    private final class StdioClient {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private let exited = DispatchSemaphore(value: 0)
        private var unread = Data()
        private var nextID = 0

        init(root: URL? = nil) throws {
            process.executableURL = try Tool.url()
            process.arguments = ["mcp"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            var environment = ProcessInfo.processInfo.environment
            environment["KNOT_CLI_STORE_ROOT"] = root?.path ?? ""
            environment[ProcessSigns.agentVariable] = ProcessSigns.agentValue
            process.environment = environment
            process.terminationHandler = { [exited] _ in exited.signal() }
            try process.run()
        }

        deinit {
            if process.isRunning { process.terminate() }
        }

        func send(_ value: Object) throws {
            var bytes = try JSONSerialization.data(withJSONObject: value)
            bytes.append(0x0A)
            try write(bytes)
        }

        func write(_ bytes: Data) throws {
            try input.fileHandleForWriting.write(contentsOf: bytes)
        }

        func request(_ method: String, _ params: Object = [:]) throws -> Object {
            nextID += 1
            try send(["jsonrpc": "2.0", "method": method, "params": params, "id": nextID])
            let message = try receive()
            try #require(message["id"] as? Int == nextID)
            return message
        }

        func receive() throws -> Object {
            let line = try #require(try readLine(), "Expected a JSON-RPC response before EOF.")
            #expect(line.count + 1 <= 512 * 1024)
            let message = try #require(try JSONSerialization.jsonObject(with: line) as? Object)
            try #require(message["jsonrpc"] as? String == "2.0")
            try #require(message["id"] != nil)
            try #require((message["result"] != nil) != (message["error"] != nil))
            return message
        }

        private func readLine() throws -> Data? {
            let deadline = ContinuousClock.now + .seconds(15)
            let handle = output.fileHandleForReading
            while true {
                if let newline = unread.firstIndex(of: 0x0A) {
                    let line = Data(unread[..<newline])
                    unread.removeSubrange(...newline)
                    return line
                }
                try #require(ContinuousClock.now < deadline, "Timed out reading server stdout.")
                var item = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&item, 1, 100)
                if ready < 0, errno == EINTR { continue }
                try #require(ready >= 0)
                if ready == 0 { continue }
                let bytes = handle.availableData
                if bytes.isEmpty {
                    try #require(unread.isEmpty, "Stdout ended with an unterminated frame.")
                    return nil
                }
                unread.append(bytes)
            }
        }

        func finish() throws {
            try input.fileHandleForWriting.close()
            #expect(try readLine() == nil, "Unexpected trailing stdout frame.")
            try #require(exited.wait(timeout: .now() + 5) == .success)
            #expect(process.terminationReason == .exit)
            #expect(process.terminationStatus == 0)
        }

        func result(_ method: String, _ params: Object = [:]) throws -> Object {
            try #require(try request(method, params)["result"] as? Object)
        }

        func call(_ name: String, _ args: Object = [:], modern: Bool = true, error: String? = nil) throws -> Object {
            var params: Object = ["name": name, "arguments": args]
            if modern { params["_meta"] = modernMeta }
            let result = try result("tools/call", params)
            #expect(result["resultType"] as? String == (modern ? completeResult : nil))
            #expect(result["isError"] as? Bool == (error != nil))
            let content = try #require(result["structuredContent"] as? Object)
            let blocks = try #require(result["content"] as? [Object])
            let text = try #require(blocks.first?["text"] as? String)
            #expect(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary == content as NSDictionary)
            if let error {
                let issue = try #require(content["error"] as? Object)
                #expect(issue["code"] as? String == error)
                #expect((issue["fix"] as? String)?.isEmpty == false)
            }
            return content
        }
    }

    private let revision2026 = "2026-07-28"
    private let completeResult = "complete"
    private var modernMeta: Object {
        [
            "io.modelcontextprotocol/protocolVersion": revision2026,
            "io.modelcontextprotocol/clientCapabilities": Object(),
        ]
    }
    private let legacyVersions = ["2025-11-25", "2025-06-18"]

    @Test("mcp-conformance-both-kinds-of-client", .tags(.named))
    func mcpBothKindsOfClient() throws {
        let store = try ToolStore()
        try store.turnOnAccess()
        let modern = try StdioClient(root: store.root)
        let direct = try modern.result("tools/list", ["_meta": modernMeta])
        #expect(direct["resultType"] as? String == "complete")
        let discovered = try modern.result("server/discover", ["_meta": modernMeta])
        #expect(discovered["resultType"] as? String == "complete")
        #expect(discovered["supportedVersions"] as? [String] == [revision2026] + legacyVersions)
        #expect((discovered["capabilities"] as? Object)?.keys.sorted() == ["tools"])
        let meta = try #require(discovered["_meta"] as? Object)
        let info = try #require(meta["io.modelcontextprotocol/serverInfo"] as? [String: String])
        #expect(info["name"] == "knot" && info["version"]?.isEmpty == false)
        #expect((discovered["instructions"] as? String)?.isEmpty == false)
        #expect(try modern.result("ping", ["_meta": modernMeta])["resultType"] as? String == "complete")
        _ = try modern.call("get_status")
        try modern.finish()

        for version in legacyVersions {
            let client = try StdioClient(root: store.root)
            let reply = try client.result(
                "initialize",
                ["protocolVersion": version, "clientInfo": ["name": "test", "version": "1"], "capabilities": [:]])
            #expect(reply["resultType"] == nil)
            #expect(reply["protocolVersion"] as? String == version)
            #expect((reply["capabilities"] as? Object)?.keys.sorted() == ["tools"])
            #expect(reply["serverInfo"] as? [String: String] == info)
            #expect(reply["instructions"] as? String == discovered["instructions"] as? String)
            try client.send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            let toolList = try client.result("tools/list")
            #expect(toolList["resultType"] == nil)
            #expect((toolList["tools"] as? [Object])?.count == 12)
            #expect(try client.result("ping").isEmpty)
            _ = try client.call("get_status", modern: false)
            try client.finish()
        }
    }

    @Test func mcpRejectsConflictingProtocolVersions() throws {
        let store = try ToolStore()
        try store.turnOnAccess()
        let client = try StdioClient(root: store.root)
        let key = "io.modelcontextprotocol/protocolVersion"
        for method in ["ping", "tools/list", "tools/call"] {
            let unmarked = try client.request(method)
            #expect((unmarked["error"] as? Object)?["code"] as? Int == -32600)
        }
        for version in legacyVersions {
            let discover = try client.request("server/discover", ["_meta": [key: version]])
            #expect((discover["error"] as? Object)?["code"] as? Int == -32600)
        }
        let oldMeta = [key: legacyVersions[0]]
        let early = try client.request("tools/call", ["_meta": oldMeta, "name": "list_notes"])
        #expect((early["error"] as? Object)?["code"] as? Int == -32600)
        for version in [legacyVersions[1], revision2026, "1900-01-01"] {
            let conflict = try client.request("initialize", ["_meta": modernMeta, "protocolVersion": version])
            #expect((conflict["error"] as? Object)?["code"] as? Int == -32602)
        }
        let mismatched = try client.request(
            "initialize", ["_meta": oldMeta, "protocolVersion": legacyVersions[1]])
        #expect((mismatched["error"] as? Object)?["code"] as? Int == -32602)
        #expect(try client.result("ping", ["_meta": modernMeta])["resultType"] as? String == "complete")

        _ = try client.result("initialize", ["_meta": oldMeta, "protocolVersion": legacyVersions[0]])
        #expect(try client.result("ping", ["_meta": oldMeta]).isEmpty)
        let switched = try client.request("ping", ["_meta": modernMeta])
        #expect((switched["error"] as? Object)?["code"] as? Int == -32600)
        let switchedLegacy = try client.request("tools/list", ["_meta": [key: legacyVersions[1]]])
        #expect((switchedLegacy["error"] as? Object)?["code"] as? Int == -32600)
        #expect(try client.result("server/discover", ["_meta": modernMeta])["resultType"] as? String == "complete")
        try client.finish()
    }

    @Test func mcpRequiresObjectClientCapabilitiesForModernRequests() throws {
        let client = try StdioClient()
        let versionKey = "io.modelcontextprotocol/protocolVersion"
        let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
        let invalidCapabilities: [Any?] = [nil, [String](), "invalid", true, 1, NSNull()]
        for method in ["ping", "tools/list", "tools/call", "server/discover"] {
            for value in invalidCapabilities {
                var meta: Object = [versionKey: revision2026]
                meta[capabilitiesKey] = value
                // request also requires the response to preserve the request ID.
                let reply = try client.request(method, ["_meta": meta, "name": "get_status"])
                #expect((reply["error"] as? Object)?["code"] as? Int == -32602)
                #expect((reply["error"] as? Object)?["message"] as? String == "Invalid params")
            }
        }
        let unversioned = try client.request("server/discover", ["_meta": [capabilitiesKey: NSNull()]])
        #expect((unversioned["error"] as? Object)?["code"] as? Int == -32602)
        #expect(try client.result("server/discover")["resultType"] as? String == "complete")
        #expect(try client.result("ping", ["_meta": modernMeta])["resultType"] as? String == "complete")
        try client.finish()
    }

    @Test func mcpRejectsInvalidFramesAndPreservesValidIDs() throws {
        let client = try StdioClient()
        let invalid: [(String, Int, Any)] = [
            (#"{"jsonrpc":"2.0","id":1,"method":"ping",}"#, -32700, NSNull()),
            (#"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#, -32600, NSNull()),
            (#"{"jsonrpc":"2.0","id":1.00000000000000001,"method":"ping"}"#, -32600, NSNull()),
            (#"{"jsonrpc":"2.0","id":true,"method":"ping"}"#, -32600, NSNull()),
            (#"{"jsonrpc":"2.0","id":"array","method":"ping","params":[]}"#, -32600, "array"),
            (#"{"jsonrpc":"2.0","id":9223372036854775807,"method":"ping","params":42}"#, -32600, Int64.max),
            (#"{"jsonrpc":"1.0","id":3,"method":"ping"}"#, -32600, 3),
        ]
        for (frame, code, id) in invalid {
            try client.write(Data((frame + "\n").utf8))
            let reply = try client.receive()
            #expect((reply["error"] as? Object)?["code"] as? Int == code)
            #expect(reply["id"] as? NSObject == id as? NSObject)
        }
        _ = try client.result("ping", ["_meta": modernMeta])
        try client.finish()
    }

    @Test("mcp-conformance-unknown-method", .tags(.named))
    func mcpUnknownMethod() throws {
        let client = try StdioClient()
        let message = try client.request("resources/list")
        let error = try #require(message["error"] as? Object)
        #expect(error["code"] as? Int == -32601)
        #expect(error["message"] as? String == "Method not found")
        try client.finish()
    }

    @Test("mcp-conformance-unsupported-version", .tags(.named))
    func mcpUnsupportedVersion() throws {
        let client = try StdioClient()
        for (method, params): (String, Object) in [
            ("initialize", ["protocolVersion": "1900-01-01"]),
            ("tools/list", ["_meta": ["io.modelcontextprotocol/protocolVersion": "1900-01-01"]]),
        ] {
            let reply = try client.request(method, params)
            #expect((reply["error"] as? Object)?["code"] as? Int == -32022)
        }
        #expect(try client.result("ping", ["_meta": modernMeta])["resultType"] as? String == "complete")
        try client.finish()
    }

    @Test("mcp-conformance-stdout-protocol-messages-only", .tags(.named))
    func mcpStdoutOnlyProtocolMessages() throws {
        let client = try StdioClient()
        try client.write(Data("{malformed\n[]\n".utf8))
        for code in [-32700, -32600] {
            let message = try client.receive()
            #expect(message["id"] is NSNull)
            #expect((message["error"] as? Object)?["code"] as? Int == code)
        }
        var oversized = Data(repeating: 0x20, count: 32 * 1024 * 1024 + 1)
        oversized.append(0x0A)
        try client.write(oversized)
        let rejected = try client.receive()
        #expect((rejected["error"] as? Object)?["message"] as? String == "MCP frame exceeds the size limit")
        try client.send(["jsonrpc": "2.0", "method": "unknown/notification"])
        try client.send([
            "jsonrpc": "2.0", "method": "ping", "id": "string-id", "params": ["_meta": modernMeta],
        ])
        let ping = try client.receive()
        #expect(ping["id"] as? String == "string-id")
        #expect((ping["result"] as? Object)?["resultType"] as? String == "complete")
        try client.finish()
    }

    @Test("mcp-conformance-exit-at-end-of-input", .tags(.named))
    func mcpExitAtEOF() throws {
        let client = try StdioClient()
        try client.finish()
    }

    @Test("mcp-access-switched-off", .tags(.named))
    func mcpAccessOffAndOn() throws {
        let store = try ToolStore()
        try store.turnOnAccess()
        let client = try StdioClient(root: store.root)
        _ = try client.call("get_status")
        try store.setAccess(false)
        _ = try client.result("server/discover")
        _ = try client.result("tools/list", ["_meta": modernMeta])
        _ = try client.call("add_note", ["placement": "new_note", "text": "Never saved"], error: "access_off")
        try store.turnOnAccess()
        let list = try client.call("list_notes")
        #expect((list["notes"] as? [Object])?.isEmpty == true)
        try client.finish()

        try store.setAccess(false)
        let startingOff = try StdioClient(root: store.root)
        _ = try startingOff.result("initialize", ["protocolVersion": legacyVersions[0]])
        _ = try startingOff.result("tools/list")
        _ = try startingOff.call("get_status", modern: false, error: "access_off")
        try startingOff.finish()
    }

    @Test("mcp-store-migrated-while-server-connected", .tags(.named))
    func mcpSchemaChangedBetweenCalls() throws {
        let store = try ToolStore()
        try store.turnOnAccess()
        let client = try StdioClient(root: store.root)
        let original = try client.call("get_status")
        #expect((original["store"] as? Object)?["schema_version"] as? Int == StoreSchema.currentVersion)
        let connection = Process()
        connection.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        connection.arguments = [
            StoreLocations.testing(root: store.root).database.path,
            "PRAGMA user_version = \(StoreSchema.currentVersion + 1)",
        ]
        connection.standardInput = FileHandle.nullDevice
        connection.standardOutput = FileHandle.nullDevice
        try connection.run()
        connection.waitUntilExit()
        try #require(connection.terminationStatus == 0)
        _ = try client.call("get_status", error: "store_newer_than_build")
        _ = try client.result("tools/list", ["_meta": modernMeta])
        _ = try client.call("get_status", error: "store_newer_than_build")
        try client.finish()
    }

    @Test func mcpReportsOlderAndMissingStoresWithoutExiting() throws {
        let store = try ToolStore(migrations: Array(StoreSchema.migrations.dropLast()))
        try store.turnOnAccess()
        let client = try StdioClient(root: store.root)
        _ = try client.call("get_status", error: "store_older_than_tool")
        try store.database.close()
        try FileManager.default.removeItem(at: StoreLocations.testing(root: store.root).database)
        _ = try client.call("get_status", error: "store_not_open")
        _ = try client.result("ping", ["_meta": modernMeta])
        try client.finish()
    }

    @Test func everyToolWorksOverStdio() throws {
        let store = try ToolStore()
        try store.turnOnAccess()
        let client = try StdioClient(root: store.root)
        let listed = try client.result("tools/list", ["_meta": modernMeta])
        let tools = try #require(listed["tools"] as? [Object])
        #expect(
            Set(tools.compactMap { $0["name"] as? String }) == [
                "get_status", "add_note", "append_note", "list_notes", "list_changes", "show_note", "search_notes",
                "edit_segment", "set_note_title", "move_segment", "delete_item", "restore_item",
            ])
        let unknown = try client.request("tools/call", ["name": "export", "_meta": modernMeta])
        #expect((unknown["error"] as? Object)?["code"] as? Int == -32602)
        _ = try client.call("get_status")
        _ = try client.call("add_note", ["text": "Missing placement"], error: "usage_invalid_argument")
        let added = try client.call("add_note", ["text": "Synthetic receipt", "placement": "new_note"])
        #expect(added["placement"] as? String == "new_note")
        let note = try #require(added["note_id"] as? String)
        let joined = try client.call("add_note", ["text": "Synthetic continuation", "placement": "window"])
        #expect(joined["placement"] as? String == "joined")
        #expect(joined["note_id"] as? String == note)
        let appended = try client.call("append_note", ["note": note, "text": "-"])
        let segment = try #require((appended["segment_ids"] as? [String])?.first)
        let shown = try client.call("show_note", ["note": note])
        #expect(shown["note_text"] as? String == "data")
        let shownNote = try #require(shown["note"] as? Object)
        let segments = try #require(shownNote["segments"] as? [Object])
        #expect(segments.count == 3)
        #expect(segments.allSatisfy { $0["origin"] as? String == "mcp" })
        #expect(segments.contains { $0["text"] as? String == "-" })
        let list = try client.call("list_notes", ["limit": 1])
        #expect((list["notes"] as? [Object])?.count == 1)
        let search = try client.call("search_notes", ["query": "receipt", "limit": 1])
        #expect((search["notes"] as? [Object])?.count == 1)
        let changes = try client.call("list_changes", ["limit": 1])
        #expect(changes["next_cursor"] as? String == changes["cursor"] as? String)
        let edited = try client.call("edit_segment", ["segment": segment, "text": "Synthetic edit"])
        #expect(edited["outcome"] as? String == "edited")
        let titled = try client.call("set_note_title", ["note": note, "text": "Synthetic title"])
        #expect(titled["outcome"] as? String == "title_set")
        let moved = try client.call("move_segment", ["segment": segment, "from": note])
        #expect(moved["outcome"] as? String == "moved")
        let returned = try client.call("move_segment", ["segment": segment, "back": true])
        #expect(returned["outcome"] as? String == "returned")
        let deleted = try client.call("delete_item", ["id": segment])
        #expect(deleted["outcome"] as? String == "deleted")
        let restored = try client.call("restore_item", ["id": segment])
        #expect(restored["outcome"] as? String == "restored")
        try client.finish()
    }

    @Test func mcpSearchPaginatesAndBoundsLargeNoteOutput() throws {
        let store = try ToolStore()
        try store.turnOnAccess()
        let client = try StdioClient(root: store.root)
        let small = try client.call("add_note", ["text": "seeded fixture", "placement": "new_note"])
        let large = try client.call(
            "add_note", ["text": "seeded " + String(repeating: "🪴", count: 80_000), "placement": "new_note"])
        let note = try #require(large["note_id"] as? String)
        #expect((large["segment_ids"] as? [String])?.count == 2)

        let list = try client.call("list_notes", ["limit": 1])
        let preview = try #require((list["notes"] as? [Object])?.first)
        let previewSegments = try #require(preview["segments"] as? [Object])
        #expect(preview["note_id"] as? String == note)
        #expect(preview["truncated"] as? Bool == true)
        let clipped = try #require(previewSegments.first)
        #expect(clipped["truncated"] as? Bool == true)
        let prefix = try #require(clipped["text"] as? String)
        #expect(prefix.hasPrefix("seeded "))
        #expect(!prefix.unicodeScalars.contains("�"))
        let shown = try client.call("show_note", ["note": note])
        #expect(shown["truncated"] as? Bool == true)
        #expect((shown["note"] as? Object)?["truncated"] as? Bool == true)

        // With a two-note limit the byte budget still leaves the small note for the next page.
        for (tool, args): (String, Object) in [
            ("list_notes", ["limit": 2]), ("search_notes", ["query": "seeded", "limit": 2]),
        ] {
            let first = try client.call(tool, args)
            #expect(first["more"] as? Bool == true)
            let firstNotes = try #require(first["notes"] as? [Object])
            #expect(firstNotes.count == 1 && firstNotes.first?["note_id"] as? String == note)
            var after = args
            after["after"] = try #require(first["next_cursor"] as? String)
            let second = try client.call(tool, after)
            let secondNotes = try #require(second["notes"] as? [Object])
            #expect(secondNotes.count == 1 && secondNotes.first?["note_id"] as? String == small["note_id"] as? String)
            #expect(second["next_cursor"] is NSNull)
        }

        let largeTitle = try client.call("set_note_title", ["note": note, "text": "Large note"])
        let smallNote = try #require(small["note_id"] as? String)
        _ = try client.call("set_note_title", ["note": smallNote, "text": "Small note"])
        let changes = try client.call("list_changes", ["limit": 2])
        let returned = try #require(changes["changes"] as? [Object])
        #expect(returned.count == 1 && returned.first?["note_id"] as? String == note)
        #expect(changes["more"] as? Bool == true)
        let cursor = try #require(changes["next_cursor"] as? String)
        #expect(cursor == largeTitle["cursor"] as? String)
        let nextChanges = try client.call("list_changes", ["after": cursor, "limit": 2])
        #expect((nextChanges["changes"] as? [Object])?.first?["note_id"] as? String == smallNote)
        try client.finish()
    }
#endif
