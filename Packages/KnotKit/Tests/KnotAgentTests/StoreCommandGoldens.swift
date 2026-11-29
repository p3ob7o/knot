import Foundation
import KnotAgent
import KnotCore
import KnotFakes
import KnotStore
import KnotTestSupport
import Testing

@Suite struct StoreCommandGoldens {
    static let cases = [
        "revision-from-before-a-restore", "emptied-note-appears-in-knot-changes",
        "golden-unsettled-note-carries-settle-time", "golden-deletion-reportable-after-the-purge",
        "golden-foreign-cursor-is-refused", "golden-open-capture-segment-not-edited-or-deleted",
        "golden-move-moved", "golden-move-not-in-that-note", "golden-move-refused-for-open-capture",
        "golden-move-returned", "golden-return-refused-segment-moved-again", "golden-return-refused-note-is-gone",
    ]

    static func file(_ name: String) -> URL { Golden.folder.appending(path: "commands/\(name).txt") }

    let text = "Synthetic capture"
    let movingText = "Synthetic segment to move"

    @Test("revision-from-before-a-restore", .tags(.named), arguments: StoreBackend.allCases)
    func revisionFromPreviousGeneration(_ backend: StoreBackend) async throws {
        let old = try await TestSession.withStore(backend) { session in
            await session.run(["add", text])
            return try #require(try await session.notes.stream(after: nil, limit: 1).notes.first)
        }
        try await TestSession.withStore(backend, generation: 1) { session in
            await session.run(["add", text])
            let id = try #require(old.segments.first?.id)
            let read = try #require(try await session.notes.segment(id))
            let stamp = try #require(old.revision(of: id))
            #expect(read.revision.storeID == stamp.storeID && read.revision.value == stamp.value)
            let before = try await session.notes.cursor()
            for example in [
                Example(["edit", id.description, "Replacement", "--if-revision", stamp.token, "--json"]),
                Example([
                    "title", old.note.id.description, "Replacement", "--if-revision", old.revision.token, "--json",
                ]),
            ] {
                let run = await session.run(example.arguments)
                checkFailure(run, .revisionForeign)
                #expect(try await session.notes.cursor() == before)
            }
            try await golden(
                Self.cases[0], on: backend, session,
                [
                    (["edit", id.description, "Replacement", "--if-revision", stamp.token, "--json"], .conflict),
                    (
                        [
                            "title", old.note.id.description, "Replacement", "--if-revision", old.revision.token,
                            "--json",
                        ], .conflict
                    ),
                ])
        }
    }

    @Test("emptied-note-appears-in-knot-changes", .tags(.named), arguments: StoreBackend.allCases)
    func emptyNoteIsDeletedOnReturn(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let (id, original, destination) = try await movedSegment(session)
            let before = try await session.notes.cursor()
            let returned = await session.run(["move", id.description, "--back"])
            #expect(returned.status == .done)
            let page = try await session.notes.changes(after: before, limit: 1)
            #expect(page.changes.count == 2)
            #expect(page.changes.first(where: { $0.noteID == destination })?.isDeleted == true)
            #expect(page.changes.first(where: { $0.noteID == original })?.isDeleted == false)
            try await golden(
                Self.cases[1], on: backend, session,
                [
                    (["changes", "--after", before.token, "--limit", "1", "--json"], .done)
                ])
        }
    }

    @Test("golden-unsettled-note-carries-settle-time", .tags(.named), arguments: StoreBackend.allCases)
    func unsettledNoteHasItsExactTime(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            await session.run(["add", text])
            let end = session.clock.now().addingTimeInterval(AppendWindow.default.length)
            let before = try await session.notes.cursor()
            let pending = await session.run(["list", "--json"])
            #expect(pending.output.contains("\"settles_at\": \"\(end.formatted(.iso8601))\""))
            try await golden(
                Self.cases[2], on: backend, session,
                [
                    (["list", "--json"], .done), (["status", "--json"], .done),
                ])
            session.clock.advance(by: AppendWindow.default.length)
            let settled = await session.run(["list", "--json"])
            #expect(settled.output.contains(#""settled": true"#))
            #expect(try await session.notes.cursor() == before)
        }
    }

    @Test("golden-deletion-reportable-after-the-purge", .tags(.named), arguments: StoreBackend.allCases)
    func deletionStillAppearsAfterPurge(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            await session.run(["add", text])
            let id = try #require(try await session.notes.stream(after: nil, limit: 1).notes.first?.note.id)
            let before = try await session.notes.cursor()
            #expect(await session.run(["delete", id.description]).status == .done)
            session.clock.advance(by: 31 * 86_400)
            _ = try await session.notes.purge(before: session.clock.now())
            #expect(try await session.notes.note(id) == nil)
            let page = try await session.notes.changes(after: before, limit: 1)
            #expect(page.changes.map(\.noteID) == [id])
            #expect(page.changes.first?.isDeleted == true)
            try await golden(
                Self.cases[3], on: backend, session,
                [
                    (["changes", "--after", before.token, "--json"], .done)
                ])
        }
    }

    @Test("golden-foreign-cursor-is-refused", .tags(.named), arguments: StoreBackend.allCases)
    func cursorFromAnotherStoreRequiresStartingOver(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let foreign = StoreCursor(storeID: session.ids.make(), generation: 0, counter: 0)
            let args = ["changes", "--after", foreign.token, "--json"]
            let run = await session.run(args)
            checkFailure(run, .cursorForeign)
            try golden(Self.cases[4], on: backend, args, run)
        }
    }

    @Test("golden-open-capture-segment-not-edited-or-deleted", .tags(.named), arguments: StoreBackend.allCases)
    func openCaptureCannotBeEditedOrDeleted(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let open = try await openCapture(session)
            let id = try #require(open.segmentIDs.first).description
            let before = try await session.notes.cursor()
            let edit = ["edit", id, "Replacement", "--json"]
            let delete = ["delete", id, "--json"]
            for args in [edit, delete] { checkFailure(await session.run(args), .segmentCaptureOpen) }
            try await golden(Self.cases[5], on: backend, session, [(edit, .conflict), (delete, .conflict)])
            #expect(try await session.notes.cursor() == before)
        }
    }

    @Test("golden-move-moved", .tags(.named), arguments: StoreBackend.allCases)
    func moveChangesBothNotes(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let (id, original) = try await twoSegments(session)
            let before = try await session.notes.cursor()
            let args = [
                "move", String(id.description.suffix(8)), "--from", String(original.description.suffix(8)), "--json",
            ]
            let run = await session.run(args)
            #expect(run.status == .done)
            #expect(run.output.contains(#""outcome": "moved""#))
            let destination = try #require(try await session.notes.segment(id)?.segment.noteID)
            let page = try await session.notes.changes(after: before, limit: 1)
            #expect(Set(page.changes.map(\.noteID)) == [original, destination])
            #expect(page.changes.allSatisfy { !$0.isDeleted })
            try golden(Self.cases[6], on: backend, args, run)
        }
    }

    @Test("golden-move-not-in-that-note", .tags(.named), arguments: StoreBackend.allCases)
    func repeatedMoveDoesNotMoveAgain(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let (id, original, destination) = try await movedSegment(session)
            #expect(await session.run(["append", destination.description, "Later capture"]).status == .done)
            let before = try await session.notes.cursor()
            let args = ["move", id.description, "--from", original.description, "--json"]
            let run = await session.run(args)
            #expect(run.status == .done)
            #expect(run.output.contains(#""outcome": "not_in_that_note""#))
            #expect(run.output.contains("\"note_id\": \"\(destination)\""))
            #expect(try await session.notes.cursor() == before)
            try golden(Self.cases[7], on: backend, args, run)
        }
    }

    @Test("golden-move-refused-for-open-capture", .tags(.named), arguments: StoreBackend.allCases)
    func cannotMoveAnOpenCapture(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            await session.run(["add", text])
            let open = try await openCapture(session)
            let id = try #require(open.segmentIDs.first)
            let before = try await session.notes.cursor()
            let args = ["move", id.description, "--from", open.noteID.description, "--json"]
            let run = await session.run(args)
            checkFailure(run, .moveRefusedOpenCapture)
            #expect(try await session.notes.cursor() == before)
            try golden(Self.cases[8], on: backend, args, run)
        }
    }

    @Test("golden-move-returned", .tags(.named), arguments: StoreBackend.allCases)
    func moveReturnsToItsFormerNote(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let (id, original, _) = try await movedSegment(session)
            let args = ["move", id.description, "--back", "--json"]
            let run = await session.run(args)
            #expect(run.status == .done && run.output.contains(#""outcome": "returned""#))
            #expect(try await session.notes.segment(id)?.segment.noteID == original)
            try golden(Self.cases[9], on: backend, args, run)
        }
    }

    @Test("golden-return-refused-segment-moved-again", .tags(.named), arguments: StoreBackend.allCases)
    func remoteMoveInvalidatesReturn(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let (id, original, destination) = try await movedSegment(session)
            // The segment comes back to the same note by sync, with a different note generation.
            if let memory = session.notes as? InMemoryNoteStore {
                try await memory.applySyncedNoteChange(id, to: original)
                try await memory.applySyncedNoteChange(id, to: destination)
            } else {
                let sync = try #require(session.sqlite?.sync)
                let started = try await sync.beginRun()
                let account = try await sync.transitionAccount(
                    "synthetic", environment: .development, generation: started)
                let generation = try await sync.observeZone(UUID(), generation: account)
                let fetch = try await sync.beginFetch(fullInventory: false, generation: generation)
                for note in [original, destination] {
                    var segment = try #require(try await session.notes.segment(id)?.segment)
                    segment.noteID = note
                    segment.noteGeneration += 1
                    session.clock.advance(by: 30)
                    _ = try await sync.applyFetchedBatch(
                        [
                            SyncFetchedRecord(
                                value: .segment(segment, assetUpload: nil), systemFields: Data([1]),
                                serverDate: session.clock.now())
                        ], fetch: fetch, generation: generation)
                }
            }
            #expect(try await session.notes.segment(id)?.segment.noteID == destination)
            let before = try await session.notes.cursor()
            let args = ["move", id.description, "--back", "--json"]
            let run = await session.run(args)
            checkFailure(run, .returnRefusedNoteChanged)
            #expect(try await session.notes.cursor() == before)
            try golden(Self.cases[10], on: backend, args, run)
        }
    }

    @Test("golden-return-refused-note-is-gone", .tags(.named), arguments: StoreBackend.allCases)
    func cannotReturnToADeletedNote(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let (id, original, _) = try await movedSegment(session)
            #expect(await session.run(["delete", original.description]).status == .done)
            let before = try await session.notes.cursor()
            let args = ["move", id.description, "--back", "--json"]
            let run = await session.run(args)
            checkFailure(run, .returnRefusedNoteGone)
            #expect(try await session.notes.cursor() == before)
            try golden(Self.cases[11], on: backend, args, run)
        }
    }

    private func twoSegments(_ session: TestSession) async throws -> (SegmentID, NoteID) {
        #expect(await session.run(["add", text]).status == .done)
        #expect(await session.run(["add", movingText]).status == .done)
        let record = try #require(try await session.notes.stream(after: nil, limit: 1).notes.first)
        return (try #require(record.segments.last?.id), record.note.id)
    }

    private func movedSegment(_ session: TestSession) async throws -> (SegmentID, NoteID, NoteID) {
        let (id, original) = try await twoSegments(session)
        let run = await session.run(["move", id.description, "--from", original.description])
        #expect(run.status == .done, "\(run.errors)")
        let destination = try #require(try await session.notes.segment(id)).segment.noteID
        #expect(destination != original)
        return (id, original, destination)
    }

    private func openCapture(_ session: TestSession) async throws -> CaptureReceipt {
        try await session.notes.record(
            NewCapture(
                id: session.ids.make(), kind: .typed,
                origin: CaptureOrigin(source: .device(session.device), surface: .macWindow),
                launchID: session.launch, placement: .window, startedAt: session.clock.now(), endedAt: nil,
                body: .text("Still typing")))
    }

    private func checkFailure(_ run: ExampleRun, _ error: KnotError, source: SourceLocation = #_sourceLocation) {
        #expect(run.status == error.exitStatus, "\(run.errors)", sourceLocation: source)
        #expect(run.output.isEmpty, sourceLocation: source)
        #expect(run.errors.contains("\"code\":\"\(error.code)\""), "\(run.errors)", sourceLocation: source)
    }

    private func golden(
        _ name: String, on backend: StoreBackend, _ arguments: [String], _ run: ExampleRun
    ) throws {
        try Golden.check(run.transcript(of: Example(arguments), tool: "knot"), against: Self.file(name), on: backend)
    }

    private func golden(
        _ name: String, on backend: StoreBackend, _ session: TestSession, _ calls: [([String], KnotCore.ExitStatus)]
    ) async throws {
        var text = ""
        for (arguments, expected) in calls {
            let run = await session.run(arguments)
            #expect(run.status == expected, "\(run.errors)")
            text += run.transcript(of: Example(arguments), tool: "knot")
        }
        try Golden.check(text, against: Self.file(name), on: backend)
    }
}
