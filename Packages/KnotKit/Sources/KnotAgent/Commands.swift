import Foundation
import KnotCore
import KnotExport

extension Session {
    func noteID(_ suffix: String?) async throws(Failure) -> NoteID {
        guard let suffix else { throw Failure(.usageInvalidArgument) }
        return try await matched(store { () async throws(KnotError) in try await notes.findNote(endingWith: suffix) })
    }

    private func segmentID(_ suffix: String?) async throws(Failure) -> SegmentID {
        guard let suffix else { throw Failure(.usageInvalidArgument) }
        return try await matched(
            store { () async throws(KnotError) in try await notes.findSegment(endingWith: suffix) })
    }

    private func matched<ID>(_ match: IDMatch<ID>) throws(Failure) -> ID {
        switch match {
        case .unique(let id): return id
        case .ambiguous: throw Failure(.idAmbiguous)
        case .notFound: throw Failure(.notFound)
        }
    }

    func show(_ arguments: Arguments) async throws(Failure) -> String {
        let id = try await noteID(arguments.id)
        let position = try await cursor()
        let record = try await store { () async throws(KnotError) in try await notes.note(id) }
        guard let record, record.isShown else { throw Failure(.notFound.with(.init(noteID: id))) }
        guard let listed = try await describe([record]).first else { throw Failure(.unexpected) }
        return render.show(listed, markdown: NoteMarkdown.render(record), cursor: position, freshness: freshness)
    }

    func search(_ arguments: Arguments) async throws(Failure) -> String {
        let query = try requiredText(arguments, command: CommandTable.search)
        let limit = arguments.integers["--limit"] ?? 10
        let position = try await cursor()
        let ids = try await store { () async throws(KnotError) in try await notes.search(query, limit: limit + 1) }
        var records: [NoteRecord] = []
        for id in ids.prefix(limit) {
            if let record = try await store({ () async throws(KnotError) in try await notes.note(id) }), record.isShown
            {
                records.append(record)
            }
        }
        return render.list(try await describe(records), more: ids.count > limit, cursor: position, freshness: freshness)
    }

    func changes(_ arguments: Arguments) async throws(Failure) -> String {
        let page = try await store { () async throws(KnotError) in
            try await notes.changes(after: arguments.cursor, limit: arguments.integers["--limit"] ?? 10)
        }
        let listed = try await describe(page.changes.compactMap(\.record))
        return render.changes(page, notes: listed, freshness: freshness)
    }

    func edit(_ arguments: Arguments) async throws(Failure) -> String {
        let text = try requiredText(arguments, command: CommandTable.edit)
        let id = try await segmentID(arguments.id)
        let before = try await cursor()
        let result = try await store { () async throws(KnotError) in
            try await notes.replaceText(
                TextReplacement(
                    segment: id, text: text, origin: .edited, writer: .commandLine,
                    ifRevision: arguments.revision))
        }
        context.notifier.postStoreChanged()
        return render.mutation(
            "edited", note: result.segment.noteID, segment: id, revision: result.revision,
            cursor: try await receiptCursor(after: before, note: result.segment.noteID) {
                $0.revision(of: id) == result.revision
            }, freshness: freshness)
    }

    func title(_ arguments: Arguments) async throws(Failure) -> String {
        let title = arguments.flags.contains("--clear") ? nil : try requiredText(arguments, command: CommandTable.title)
        let id = try await noteID(arguments.id)
        let before = try await cursor()
        let result = try await store { () async throws(KnotError) in
            try await notes.setTitle(title, of: id, ifRevision: arguments.revision)
        }
        context.notifier.postStoreChanged()
        return render.mutation(
            title == nil ? "title_cleared" : "title_set", note: id, segment: nil, revision: result.revision,
            cursor: try await receiptCursor(after: before, note: id) { $0.revision == result.revision },
            freshness: freshness)
    }

    private func receiptCursor(
        after before: StoreCursor, note: NoteID, matches: (NoteRecord) -> Bool
    ) async throws(Failure) -> StoreCursor {
        let page = try await afterWrite { () async throws(KnotError) in try await notes.changes(after: before, limit: 1)
        }
        // Changes coalesces multiple writes to one note. The next counter and the exact
        // page boundary prove that this cursor can skip only our own mutation.
        guard page.changes.count == 1, let change = page.changes.first, change.noteID == note,
            change.counter == page.cursor.counter, isNextCommit(page.cursor, after: before),
            let record = change.record, matches(record)
        else { return before }
        return page.cursor
    }

    private func isNextCommit(_ cursor: StoreCursor, after before: StoreCursor) -> Bool {
        cursor.storeID == before.storeID && cursor.generation == before.generation && cursor.counter > before.counter
            && cursor.counter - before.counter == 1
    }

    private func committedNote(
        _ id: NoteID, at commit: StoreCursor, after before: StoreCursor
    ) async throws(Failure) -> NoteRecord? {
        guard isNextCommit(commit, after: before) else { return nil }
        let record = try await afterWrite { () async throws(KnotError) in try await notes.note(id) }
        let expected = StampedRevision(storeID: commit.storeID, generation: commit.generation, value: commit.counter)
        return record?.revision == expected ? record : nil
    }

    func move(_ arguments: Arguments) async throws(Failure) -> String {
        let id = try await segmentID(arguments.id)
        let moved: MoveOutcome
        let outcome: String
        if arguments.flags.contains("--back") {
            let current = try await segment(id)
            moved = try await store { () async throws(KnotError) in
                try await notes.returnToFormerNote(id, from: current.segment.noteID)
            }
            outcome = "returned"
        } else {
            let from: NoteID
            if let full = arguments.from.flatMap(NoteID.init) {
                from = full
            } else {
                from = try await noteID(arguments.from)
            }
            let result = try await store { () async throws(KnotError) in try await notes.move(id, from: from) }
            switch result {
            case .moved(let change):
                moved = change
                outcome = "moved"
            case .notInThatNote(let segment, let current):
                return render.notInThatNote(
                    segment, from: from, current: current, cursor: try await cursor(),
                    freshness: freshness)
            }
        }
        context.notifier.postStoreChanged()
        return render.move(outcome, change: moved, freshness: freshness)
    }

    func deleteOrRestore(_ command: Command, _ arguments: Arguments) async throws(Failure) -> String {
        guard let suffix = arguments.id else { throw Failure(.usageInvalidArgument, command: command) }
        let note = try await store { () async throws(KnotError) in try await notes.findNote(endingWith: suffix) }
        let segment = try await store { () async throws(KnotError) in try await notes.findSegment(endingWith: suffix) }
        let restore = command == CommandTable.restore
        let startingCursor = try await cursor()
        switch (note, segment) {
        case (.unique(let id), .notFound):
            let before = try await store { () async throws(KnotError) in try await notes.note(id) }
            let cursor = try await store { () async throws(KnotError) in
                if restore { return try await notes.restore(.note(id)) }
                return try await notes.delete(.note(id))
            }
            context.notifier.postStoreChanged()
            let updated = try await committedNote(id, at: cursor, after: startingCursor)
            let expectedChange =
                (before.map { ($0.note.deletedAt != nil) == restore } ?? false)
                && (updated.map { ($0.note.deletedAt == nil) == restore } ?? false)
            return render.mutation(
                restore ? "restored" : "deleted", note: id, segment: nil,
                revision: expectedChange ? updated?.revision : nil, cursor: cursor, freshness: freshness)
        case (.notFound, .unique(let id)):
            let before = try await self.segment(id)
            let restoreTarget: RestoreTarget = before.segment.deletedAt == nil ? .replacedText(id) : .segment(id)
            let cursor = try await store { () async throws(KnotError) in
                if restore { return try await notes.restore(restoreTarget) }
                return try await notes.delete(.segment(id))
            }
            context.notifier.postStoreChanged()
            let textRestored = restore && restoreTarget == .replacedText(id)
            let outcome = restore ? (textRestored ? "text_restored" : "restored") : "deleted"
            let updated = try await committedNote(before.segment.noteID, at: cursor, after: startingCursor)
            // Soft deletion and its undo leave the segment's text revision alone.
            var expectedRevision = before.revision
            if textRestored { expectedRevision.value += 1 }
            let revision = updated?.revision(of: id)
            let expectedChange =
                (restore || before.segment.deletedAt == nil)
                && (updated?.segments.first { $0.id == id }.map { ($0.deletedAt == nil) == restore } ?? false)
            return render.mutation(
                outcome, note: before.segment.noteID, segment: id,
                revision: expectedChange && revision == expectedRevision ? revision : nil, cursor: cursor,
                freshness: freshness)
        case (.notFound, .notFound): throw Failure(.notFound)
        default: throw Failure(.idAmbiguous)
        }
    }

    private func segment(_ id: SegmentID) async throws(Failure) -> SegmentRead {
        guard let segment = try await store({ () async throws(KnotError) in try await notes.segment(id) }) else {
            throw Failure(.notFound.with(.init(segmentID: id)))
        }
        return segment
    }

    private func afterWrite<Value>(_ read: () async throws(KnotError) -> Value) async throws(Failure) -> Value {
        do {
            return try await read()
        } catch {
            // A failed read after the mutation must never claim that nothing was written.
            throw Failure(
                KnotError(
                    code: error.code, errorClass: error.errorClass, next: error.next,
                    retry: .notSafe, written: .contentKept, exitStatus: error.exitStatus,
                    context: error.context))
        }
    }
}
