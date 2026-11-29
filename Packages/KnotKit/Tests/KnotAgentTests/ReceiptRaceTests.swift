import Foundation
import KnotAgent
import KnotCore
import Testing

@Suite struct ReceiptRaceTests {
    @Test(arguments: [("edit", false), ("edit", true), ("title", false), ("title", true)], StoreBackend.allCases)
    func editAndTitleLeaveAConcurrentNoteInTheChangeStream(
        scenario: (String, Bool), backend: StoreBackend
    ) async throws {
        let (command, competingWriteFirst) = scenario
        try await TestSession.withStore(backend) { session in
            await session.run(["add", "Synthetic first note"])
            await session.run(["add", "--new", "Synthetic second note"])
            let records = try await session.notes.stream(after: nil, limit: 2).notes
            let changed = try #require(records.first)
            let other = try #require(records.last)
            let segment = try #require(changed.segments.first)
            let before = try await session.notes.cursor()
            let hook: ReceiptStore.Write = { () async throws(KnotError) in
                _ = try await session.notes.setTitle("Concurrent title", of: other.note.id, ifRevision: nil)
            }
            var context = session.context()
            context.notes = ReceiptStore(base: session.notes, competingWriteFirst: competingWriteFirst, write: hook)
            let id = command == "edit" ? segment.id.description : changed.note.id.description
            let result = await session.run([command, id, "CLI replacement", "--json"], in: context)
            #expect(result.status == .done)
            let receipt = try object(result.output)
            let cursor = try #require((receipt["cursor"] as? String).flatMap(StoreCursor.init(token:)))
            let polled = try await session.notes.changes(after: cursor, limit: 10)
            #expect(polled.changes.contains { $0.noteID == other.note.id })
            #expect(cursor.counter == before.counter + (competingWriteFirst ? 0 : 1))
        }
    }

    @Test(
        arguments: [
            ("delete", false, false), ("delete", true, false), ("restore", false, false), ("restore", true, false),
            ("delete", false, true), ("delete", true, true), ("restore", false, true), ("restore", true, true),
        ], StoreBackend.allCases)
    func deleteAndRestoreOmitAConcurrentRevision(scenario: (String, Bool, Bool), backend: StoreBackend)
        async throws
    {
        let (command, useSegment, sameOperationFirst) = scenario
        try await TestSession.withStore(backend) { session in
            await session.run(["add", "Synthetic note"])
            let record = try #require(try await session.notes.stream(after: nil, limit: 1).notes.first)
            let segment = try #require(record.segments.first)
            let deleteTarget: StoreTarget = useSegment ? .segment(segment.id) : .note(record.note.id)
            let restoreTarget: RestoreTarget = useSegment ? .segment(segment.id) : .note(record.note.id)
            if command == "restore" { _ = try await session.notes.delete(deleteTarget) }
            let before = try await session.notes.cursor()
            let hook: ReceiptStore.Write = { () async throws(KnotError) in
                if sameOperationFirst {
                    if command == "restore" {
                        _ = try await session.notes.restore(restoreTarget)
                    } else {
                        _ = try await session.notes.delete(deleteTarget)
                    }
                } else if useSegment {
                    _ = try await session.notes.replaceText(
                        TextReplacement(segment: segment.id, text: "Concurrent edit", origin: .edited, writer: .app))
                } else {
                    _ = try await session.notes.setTitle("Concurrent title", of: record.note.id, ifRevision: nil)
                }
            }
            var context = session.context()
            context.notes = ReceiptStore(base: session.notes, competingWriteFirst: sameOperationFirst, write: hook)
            let id = useSegment ? segment.id.description : record.note.id.description
            let result = await session.run([command, id, "--json"], in: context)
            #expect(result.status == .done)
            let receipt = try object(result.output)
            #expect(receipt["revision"] is NSNull)
            let cursor = try #require((receipt["cursor"] as? String).flatMap(StoreCursor.init(token:)))
            #expect(cursor.counter == before.counter + 1)
            #expect(try await session.notes.cursor().counter == cursor.counter + (sameOperationFirst ? 0 : 1))
        }
    }

    private func object(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }
}

/// Places the competing write immediately before or after the CLI's write, without a timed race.
private struct ReceiptStore: NoteStore {
    typealias Write = @Sendable () async throws(KnotError) -> Void
    let base: any NoteStore
    let competingWriteFirst: Bool
    let write: Write

    func cursor() async throws(KnotError) -> StoreCursor { try await base.cursor() }
    func storeMetadata() async throws(KnotError) -> StoreMetadata { try await base.storeMetadata() }
    func findNote(endingWith suffix: String) async throws(KnotError) -> IDMatch<NoteID> {
        try await base.findNote(endingWith: suffix)
    }
    func findSegment(endingWith suffix: String) async throws(KnotError) -> IDMatch<SegmentID> {
        try await base.findSegment(endingWith: suffix)
    }
    func note(_ id: NoteID) async throws(KnotError) -> NoteRecord? { try await base.note(id) }
    func segment(_ id: SegmentID) async throws(KnotError) -> SegmentRead? { try await base.segment(id) }
    func changes(after cursor: StoreCursor?, limit: Int) async throws(KnotError) -> ChangePage {
        try await base.changes(after: cursor, limit: limit)
    }
    func replaceText(_ replacement: TextReplacement) async throws(KnotError) -> TextReplacementResult {
        if competingWriteFirst { try await write() }
        let result = try await base.replaceText(replacement)
        if !competingWriteFirst { try await write() }
        return result
    }
    func setTitle(_ title: String?, of note: NoteID, ifRevision: StampedRevision?) async throws(KnotError) -> NoteRead {
        if competingWriteFirst { try await write() }
        let result = try await base.setTitle(title, of: note, ifRevision: ifRevision)
        if !competingWriteFirst { try await write() }
        return result
    }
    func delete(_ target: StoreTarget) async throws(KnotError) -> StoreCursor {
        if competingWriteFirst { try await write() }
        let cursor = try await base.delete(target)
        if !competingWriteFirst { try await write() }
        return cursor
    }
    func restore(_ target: RestoreTarget) async throws(KnotError) -> StoreCursor {
        if competingWriteFirst { try await write() }
        let cursor = try await base.restore(target)
        if !competingWriteFirst { try await write() }
        return cursor
    }

    // Commands under test do not use these ports.
    func changeSignals() -> AsyncStream<StoreCursor> { AsyncStream { $0.finish() } }
    func predictPlacement(_ request: AppendRequest, kind: SegmentKind, surface: CaptureSurface)
        async throws(KnotError) -> AppendDecision
    { throw KnotError.portUnavailable }
    func ingest(_ capture: NewCapture) async throws(KnotError) -> IngestResult { throw KnotError.portUnavailable }
    func recordKeptItem(_ item: KeptInboxItem) async throws(KnotError) -> IngestResult {
        throw KnotError.portUnavailable
    }
    func record(_ capture: NewCapture) async throws(KnotError) -> CaptureReceipt { throw KnotError.portUnavailable }
    func checkpoint(_ checkpoint: CaptureCheckpoint) async throws(KnotError) -> CheckpointResult {
        throw KnotError.portUnavailable
    }
    func end(_ end: CaptureEnd) async throws(KnotError) -> CaptureReceipt { throw KnotError.portUnavailable }
    func openCaptures() async throws(KnotError) -> [Capture] { throw KnotError.portUnavailable }
    func capture(_ id: CaptureID) async throws(KnotError) -> Capture? { throw KnotError.portUnavailable }
    func asset(_ id: AssetID) async throws(KnotError) -> Asset? { throw KnotError.portUnavailable }
    func stream(after position: StreamPosition?, limit: Int) async throws(KnotError) -> StreamPage {
        throw KnotError.portUnavailable
    }
    func search(_ query: String, limit: Int) async throws(KnotError) -> [NoteID] { throw KnotError.portUnavailable }
    func clearArrivalMarks(in note: NoteID) async throws(KnotError) { throw KnotError.portUnavailable }
    func move(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveResult {
        throw KnotError.portUnavailable
    }
    func returnToFormerNote(_ segment: SegmentID, from note: NoteID) async throws(KnotError) -> MoveOutcome {
        throw KnotError.portUnavailable
    }
    func setState(_ state: SegmentState, of segment: SegmentID) async throws(KnotError) -> SegmentRead {
        throw KnotError.portUnavailable
    }
    func appendTranscript(_ run: TranscriptionRun, to segment: SegmentID, job: JobID) async throws(KnotError)
        -> SegmentRead
    { throw KnotError.portUnavailable }
    func applyCleanup(_ result: CleanupResult, to segment: SegmentID) async throws(KnotError)
        -> CleanupApplied
    { throw KnotError.portUnavailable }
    @discardableResult
    func saveJob(_ job: Job) async throws(KnotError) -> Job { throw KnotError.portUnavailable }
    func jobs(for segment: SegmentID?) async throws(KnotError) -> [Job] { throw KnotError.portUnavailable }
    func purge(before date: Date) async throws(KnotError) -> PurgeResult { throw KnotError.portUnavailable }
    func removeRecording(of segment: SegmentID) async throws(KnotError) -> Asset { throw KnotError.portUnavailable }
}
