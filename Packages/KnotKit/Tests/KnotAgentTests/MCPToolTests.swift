import Foundation
import KnotCore
import KnotFakes
import KnotStore
import Testing

@testable import KnotAgent

private typealias Object = [String: Any]

private struct ToolSession {
    var server = MCPServer(tool: TestSession.tool, schemaVersion: StoreSchema.currentVersion)
    let store: TestSession

    mutating func call(_ name: String, _ args: Object = [:], error: String? = nil) async throws -> Object {
        let request: Object = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": name, "arguments": args,
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": Object(),
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: request)
        let context = store.context()
        let message = await server.reply(to: data) { context }
        let result = try #require(message?["result"] as? Object)
        #expect(result["resultType"] as? String == "complete")
        #expect(result["isError"] as? Bool == (error != nil))
        let structured = try #require(result["structuredContent"] as? Object)
        if let error { #expect((structured["error"] as? Object)?["code"] as? String == error) }
        let printed = store.output.take()
        #expect(printed.output.isEmpty && printed.errors.isEmpty)
        return structured
    }
}

@Test(arguments: StoreBackend.allCases)
func everyMCPToolWorksWithBothStores(_ backend: StoreBackend) async throws {
    try await TestSession.withStore(backend) { store in
        var client = ToolSession(store: store)
        let status = try await client.call("get_status")
        #expect((status["store"] as? Object)?["schema_version"] as? Int == StoreSchema.currentVersion)
        let first = try await client.call("add_note", ["placement": "new_note", "text": "Synthetic one"])
        #expect(first["placement"] as? String == "new_note")
        let note = try #require(first["note_id"] as? String)
        let appended = try await client.call("append_note", ["note": note, "text": "Synthetic append"])
        let segment = try #require((appended["segment_ids"] as? [String])?.first)
        let joined = try await client.call("add_note", ["placement": "window", "text": "Synthetic join"])
        #expect(joined["placement"] as? String == "joined" && joined["note_id"] as? String == note)
        store.clock.advance(by: 30)
        let second = try await client.call("add_note", ["placement": "new_note", "text": "Synthetic two"])
        let latest = try await client.call("list_notes", ["limit": 1])
        let page = try #require(latest["notes"] as? [Object])
        #expect(page.count == 1 && page.first?["note_id"] as? String == second["note_id"] as? String)
        let next = try #require(latest["next_cursor"] as? String)
        let older = try await client.call("list_notes", ["limit": 1, "after": next])
        let olderNotes = try #require(older["notes"] as? [Object])
        #expect(olderNotes.count == 1 && olderNotes.first?["note_id"] as? String == note)
        #expect(older["next_cursor"] is NSNull)
        _ = try await client.call("list_notes", ["limit": true], error: "usage_invalid_argument")
        _ = try await client.call(
            "search_notes", ["query": "synthetic", "limit": 101], error: "usage_invalid_argument")
        let search = try await client.call("search_notes", ["query": "synthetic", "limit": 1])
        #expect((search["notes"] as? [Object])?.count == 1 && search["more"] as? Bool == true)
        #expect(search["cursor"] is String)
        let match = try #require((search["notes"] as? [Object])?.first)
        #expect(match["note_id"] as? String == second["note_id"] as? String)
        let searchCursor = try #require(search["next_cursor"] as? String)
        let nextSearch = try await client.call(
            "search_notes", ["query": "synthetic", "limit": 1, "after": searchCursor])
        #expect((nextSearch["notes"] as? [Object])?.first?["note_id"] as? String == note)
        #expect(nextSearch["next_cursor"] is NSNull)
        _ = try await client.call(
            "search_notes", ["query": "different", "after": searchCursor], error: "usage_invalid_argument")
        _ = try await client.call(
            "search_notes", ["query": "synthetic", "after": "bad"], error: "usage_invalid_argument")

        let changes = try await client.call("list_changes", ["limit": 1])
        let after = try #require(changes["next_cursor"] as? String)
        let changedNotes = try #require(changes["changes"] as? [Object])
        #expect(changedNotes.contains { $0["note_id"] as? String == note })

        let shown = try await client.call("show_note", ["note": note])
        #expect(shown["note_text"] as? String == "data")
        let md = try #require(shown["markdown"] as? String)
        #expect(md.contains("Synthetic append"))
        let edited = try await client.call("edit_segment", ["segment": segment, "text": "Synthetic edit"])
        #expect(edited["outcome"] as? String == "edited")
        _ = try await client.call(
            "search_notes", ["query": "synthetic", "after": searchCursor], error: "cursor_foreign")
        let nextChanges = try await client.call("list_changes", ["limit": 1, "after": after])
        let nextNotes = try #require(nextChanges["changes"] as? [Object])
        #expect(nextNotes.first?["note_id"] as? String == note)
        #expect(nextChanges["next_cursor"] as? String != after)
        let titled = try await client.call("set_note_title", ["note": note, "text": "Synthetic title"])
        #expect(titled["outcome"] as? String == "title_set")
        let cleared = try await client.call("set_note_title", ["note": note, "clear": true])
        #expect(cleared["outcome"] as? String == "title_cleared")
        _ = try await client.call("move_segment", ["segment": segment, "back": 1], error: "usage_invalid_argument")
        let moved = try await client.call("move_segment", ["segment": segment, "from": note])
        #expect(moved["outcome"] as? String == "moved")
        let returned = try await client.call("move_segment", ["segment": segment, "back": true])
        #expect(returned["outcome"] as? String == "returned")
        let deleted = try await client.call("delete_item", ["id": segment])
        #expect(deleted["outcome"] as? String == "deleted")
        let restored = try await client.call("restore_item", ["id": segment])
        #expect(restored["outcome"] as? String == "restored")
    }
}

@Test func mcpChecksTheMilestoneGateBeforeLoadingSettings() async throws {
    let store = TestSession()
    let context = store.context(settings: FailingSettings(error: .unexpected))
    var closed = context
    closed.gates = MilestoneGates(level: .m3)
    var server = MCPServer(tool: TestSession.tool, schemaVersion: StoreSchema.currentVersion)
    let request = Data(
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_status","_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}"#
            .utf8)
    let response = await server.reply(to: request) { closed }
    let result = try #require(response?["result"] as? Object)
    #expect(result["isError"] as? Bool == true)
    #expect(((result["structuredContent"] as? Object)?["error"] as? Object)?["code"] as? String == "access_off")
}

@Test func mcpSearchContinuesPastOneThousandMatches() async throws {
    let fixture = TestSession()
    let storeID: StoreID = fixture.ids.make()
    let seed = try (0...1_000).map { index in
        let date = fixture.clock.now().addingTimeInterval(Double(index - 2_000))
        let note = Build.note(fixture.ids.make(), at: date)
        let segment = try Build.typed(
            fixture.ids.make(), in: note.id, from: date, to: date, text: "Synthetic match \(index)", origin: .mcp)
        return NoteRecord(note: note, segments: [segment], storeID: storeID, generation: 0)
    }
    let store = TestSession(seed: seed)
    let memory = try #require(store.notes as? InMemoryNoteStore)
    await memory.setMetadata(schemaVersion: StoreSchema.currentVersion)
    var client = ToolSession(store: store)
    let query = "synthetic"
    let start = NoteSearchCursor(
        store: try await store.notes.cursor(), queryDigest: NoteSearchCursor.digest(query), offset: 999)
    let page = try await client.call("search_notes", ["query": query, "limit": 1, "after": start.token])
    let notes = try #require(page["notes"] as? [Object])
    #expect(notes.count == 1)
    #expect(notes.first?["note_id"] as? String == seed[1].note.id.description)
    #expect(page["more"] as? Bool == true)
    let next = try #require(page["next_cursor"] as? String)

    let last = try await client.call("search_notes", ["query": query, "limit": 1, "after": next])
    let tail = try #require(last["notes"] as? [Object])
    #expect(tail.count == 1)
    #expect(tail.first?["note_id"] as? String == seed[0].note.id.description)
    #expect(last["more"] as? Bool == false)
    #expect(last["next_cursor"] is NSNull)
}

@Test(arguments: [98_302, 98_303, 98_304, 98_305])
func mcpNoteBudgetIncludesTheArrayBrackets(_ noteBytes: Int) throws {
    var note: Object = ["note_id": "synthetic", "segments": [["text": ""]]]
    let overhead = try JSONSerialization.data(withJSONObject: note).count
    note["segments"] = [["text": String(repeating: "a", count: noteBytes - overhead)]]
    #expect(try JSONSerialization.data(withJSONObject: note).count == noteBytes)

    let result = try MCPResultBudget.apply(
        to: ["notes": [note], "more": false, "page_cursors": ["synthetic"]], command: CommandTable.list)
    let notes = try #require(result["notes"] as? [Object])
    try #require(notes.count == 1)
    #expect(try JSONSerialization.data(withJSONObject: notes).count <= 98_304)
    #expect(notes[0]["note_id"] as? String == "synthetic")
    #expect((notes[0]["truncated"] as? Bool == true) == (noteBytes > 98_302))
    #expect(result["more"] as? Bool == false)
    #expect(result["next_cursor"] is NSNull)
}
