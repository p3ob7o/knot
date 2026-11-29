import Foundation
import GRDB
import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotStore

/// Every query in the `NoteStore` contract has an index, a stream page is one query, and the
/// test shows each query's plan (docs/architecture.md §17). The gate asserts plans and counts
/// of operations, never times.
@Suite struct QueryPlanTests {
    /// The statements a store ran, as SQL with no values.
    final class Statements: Sendable {
        private let seen = Mutex<[String]>([])

        func add(_ sql: String) { seen.withLock { $0.append(sql) } }

        var all: [String] { seen.withLock { $0 } }

        func clear() { seen.withLock { $0 = [] } }
    }

    /// What a query may scan whole, because it does not grow with the notes: one constant row,
    /// the schema, the configuration of each full-text table, and `page`, the stream's page
    /// of rows, which its own query reads through `note_stream` to the page's limit. Any other
    /// scan, by a table's name or by an alias, is a scan of a table that grows.
    static let smallScans: Set<String> = [
        "CONSTANT ROW", "sqlite_master", "page", "main.segment_search_config", "main.title_search_config",
    ]

    /// The partial indexes whose scan reads only the rows a query wants.
    static let boundedIndexes = [
        "capture_open", "note_stream", "note_deleted", "segment_deleted", "note_sendable", "segment_sendable",
    ]

    /// The plan lines of one statement that scan whole what grows with the notes. Every scan is
    /// one unless it is shown to read only what it wants.
    static func unindexedScans(in plan: [String]) -> [String] {
        plan.filter { line in
            guard line.hasPrefix("SCAN ") else { return false }
            let scanned = String(line.dropFirst("SCAN ".count))
            if smallScans.contains(scanned) { return false }
            // A scan through an index reads the whole index, unless the index is partial and
            // holds only what the query wants, such as open captures or soft-deleted items.
            for index in boundedIndexes where line.hasSuffix("USING INDEX \(index)") { return false }
            // A full-text table is searched through its index when the plan names a constraint.
            if let index = line.range(of: "VIRTUAL TABLE INDEX ") {
                let constraint = line[index.upperBound...].split(separator: ":", maxSplits: 1)
                return constraint.count < 2 || constraint[1].isEmpty
            }
            return true
        }
    }

    @Test("query-plan-shows-index-for-every-query", .tags(.named))
    func queryPlanShowsIndexForEveryQuery() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let statements = Statements()
        let hooks = StoreHooks(statements: { statements.add($0) })
        // Every query that the whole contract suite makes the store run.
        let factory: NoteStoreFactory = { setup in
            do {
                let database = try StoreDatabase.open(
                    locations: .testing(root: folders.make()), role: .app, clock: setup.clock, ids: setup.ids,
                    creation: StoreCreation(deviceID: setup.deviceID, generation: setup.generation), hooks: hooks)
                let notes = NoteRepository(database: database)
                try await setWindow(setup.window, in: database)
                if !setup.seed.isEmpty { try await notes.seed(setup.seed) }
                return NoteStoreSubject(store: notes) { try await notes.applySyncedNoteChange($0, to: $1) }
            } catch {
                Issue.record("The store did not open: \(error)")
                return NoteStoreSubject(store: UnavailableNoteStore(), applySyncedNoteChange: nil)
            }
        }
        try await NoteStoreContract.run(factory)
        for check in NoteStoreContract.recentlyDeletedChecks { try await check.run(factory) }
        // And the purge with work to do, which the suite reaches only in part.
        let clock = FakeClock(Captures.base)
        let ids = SeededIDGenerator(seed: 61, clock: clock)
        let database = try openStore(in: folders.make(), clock: clock, ids: ids, hooks: hooks)
        let notes = NoteRepository(database: database)
        let captures = Captures(clock: clock, ids: ids, device: database.deviceID)
        let receipt = try await notes.record(captures.typed("A synthetic line", from: 0, to: 1))
        let segmentID = try #require(receipt.segmentIDs.first)
        _ = try await notes.delete(.segment(segmentID))
        _ = try await notes.delete(.note(receipt.noteID))
        let beforeRecentlyDeleted = statements.all.count
        _ = try await notes.recentlyDeleted()
        let recentlyDeletedQueries = Set(statements.all.dropFirst(beforeRecentlyDeleted).filter(Self.isQuery))
        clock.advance(by: 40 * 86_400)
        _ = try await notes.purge(before: clock.now())

        let queries = Set(statements.all.filter(Self.isQuery))
        #expect(queries.count > 30, "The suite ran the store's queries: \(queries.count).")
        let plans = try await Self.explain(queries, in: database)
        for (sql, plan) in plans {
            let scans = Self.unindexedScans(in: plan)
            #expect(scans.isEmpty, "A query with no index:\n\(sql)\n\(plan.joined(separator: "\n"))")
        }
        for table in ["note", "segment"] {
            let lookup = try #require(
                plans.first { sql, _ in
                    recentlyDeletedQueries.contains(sql) && sql.contains("FROM \(table) ")
                        && sql.contains("deleted_at IS NOT NULL")
                })
            let index = "\(table)_deleted"
            #expect(
                lookup.plan.contains { $0.split(separator: " ").contains(Substring(index)) },
                "Expected \(index) in the plan for \(lookup.sql): \(lookup.plan)")
        }
        print(
            "The plan of every query in the NoteStore contract:\n"
                + plans.map { "\($0.sql)\n    " + $0.plan.joined(separator: "\n    ") }.joined(separator: "\n\n"))
    }

    @Test func cliStatusAndLookupQueriesUseTheirIndexes() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let statements = Statements()
        let replica = try await SyncStoreTests.Replica(
            in: folders.make(), hooks: StoreHooks(statements: { statements.add($0) }))
        defer { try? replica.db.close() }
        try await replica.fetchReady()
        let receipt = try await replica.record()
        let note = receipt.noteID
        let segment = try #require(receipt.segmentIDs.first)

        statements.clear()
        _ = try await replica.notes.storeMetadata()
        #expect(statements.all.contains("PRAGMA user_version"))
        _ = try await replica.notes.findNote(endingWith: note.description)
        _ = try await replica.notes.findNote(endingWith: String(note.description.suffix(8)))
        _ = try await replica.notes.findSegment(endingWith: segment.description)
        _ = try await replica.notes.findSegment(endingWith: String(segment.description.suffix(35)))
        _ = try await replica.notes.predictPlacementForecast(
            AppendRequest(startedAt: replica.captures.at(2), source: .cli), kind: .typed, surface: .commandLine)

        let plans = try await Self.explain(Set(statements.all.filter(Self.isQuery)), in: replica.db)
        for (sql, plan) in plans {
            #expect(Self.unindexedScans(in: plan).isEmpty, "A query with no index:\n\(sql)\n\(plan)")
        }
        for (sqlFragment, index) in [
            ("FROM store_meta WHERE singleton =", "INTEGER PRIMARY KEY"),
            ("FROM sync_control WHERE singleton =", "INTEGER PRIMARY KEY"),
            ("FROM sync_state WHERE account_digest =", "PRIMARY KEY"),
            ("FROM note WHERE id =", "sqlite_autoindex_note_1"),
            ("FROM note WHERE substr(id, 29) =", "note_id_suffix"),
            ("FROM segment WHERE id =", "sqlite_autoindex_segment_1"),
            ("FROM segment WHERE substr(id, 29) =", "segment_id_suffix"),
            ("segment.ended_at IS NOT NULL", "segment_window"),
        ] {
            let plan = try #require(plans.first { $0.sql.contains(sqlFragment) }?.plan)
            #expect(plan.contains { $0.hasPrefix("SEARCH ") && $0.contains(index) }, "Expected \(index) in \(plan)")
        }
    }

    @Test func syncQueriesUseTheirScopeAndRecordIndexes() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let statements = Statements()
        let replica = try await SyncStoreTests.Replica(
            in: folders.make(), hooks: StoreHooks(statements: { statements.add($0) }))
        statements.clear()
        let receipt = try await replica.record()
        _ = try await replica.record(15)
        try await replica.fetchReady()
        let send = try await replica.sync.beginSend(generation: replica.generation)
        let pending = try await replica.pending(send)
        try await replica.acknowledge(pending, send: send)
        let fetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        let parent: NoteID = replica.captures.ids.make()
        let segment = try replica.segment(in: parent)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.segment(segment, assetUpload: nil))], fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [replica.incoming(.note(Note(id: parent, createdAt: Captures.base)))],
            fetch: fetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(
            fetch, everyZoneSucceeded: true, largeDeleteShare: 1, generation: replica.generation)
        #expect(try await replica.notes.note(receipt.noteID)?.note.deletedAt != nil)
        let opaque = SyncStoreTests.opaque()
        let opaqueFetch = try await replica.sync.beginFetch(fullInventory: true, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueRecords: [opaque], fetch: opaqueFetch, generation: replica.generation)
        _ = try await replica.sync.settleFetch(
            opaqueFetch, everyZoneSucceeded: true, opaqueInventoryZones: ["Stream"], generation: replica.generation)
        let opaqueSend = try await replica.sync.beginSend(generation: replica.generation)
        _ = try await replica.sync.pendingOpaqueRecords(
            send: opaqueSend, generation: replica.generation, after: opaque.key)
        _ = try await replica.sync.opaqueRecord(opaque.key, generation: replica.generation)
        let opaqueRemoval = try await replica.sync.beginFetch(fullInventory: false, generation: replica.generation)
        _ = try await replica.sync.applyFetchedBatch(
            [], opaqueDeletions: [SyncOpaqueDeletion(key: opaque.key, serverDate: replica.captures.at(20))],
            fetch: opaqueRemoval, generation: replica.generation)
        _ = try await replica.sync.settleFetch(opaqueRemoval, everyZoneSucceeded: true, generation: replica.generation)
        _ = try await replica.sync.diagnostics()
        let queries = Set(
            statements.all.filter {
                Self.isQuery($0)
                    && ($0.contains("sync_") || $0.contains("change_log") || $0.contains("COUNT(*) FROM note"))
            })
        let plans = try await Self.explain(queries, in: replica.db)
        #expect(plans.count > 15)
        #expect(plans.contains { $0.0.contains("COUNT(*) FROM note") })
        for (sql, plan) in plans {
            let scans = Self.unindexedScans(in: plan)
            // The diagnostic explicitly totals the entire pending queue.
            if sql == "SELECT COUNT(*) FROM change_log" {
                #expect(!plan.isEmpty)
                continue
            }
            #expect(scans.isEmpty, "A sync query with no index:\n\(sql)\n\(plan)")
        }
        for (fragment, index) in [
            ("FROM change_log AS c INDEXED BY", "change_log_send_order"),
            ("FROM sync_orphan INDEXED BY", "sync_orphan_parent"),
            ("\nJOIN change_log AS c ON c.record_type = 'opaque'", "USING PRIMARY KEY"),
            ("LEFT JOIN change_log AS c ON c.record_type = 'opaque'", "USING PRIMARY KEY"),
            ("SELECT deleted_at FROM sync_opaque_tombstone", "USING PRIMARY KEY"),
        ] {
            let plan = try #require(plans.first { $0.0.contains(fragment) }?.1)
            #expect(plan.contains { $0.contains(index) }, "Expected \(index) in \(plan)")
        }
    }

    private static func explain(_ queries: Set<String>, in database: StoreDatabase) async throws
        -> [(sql: String, plan: [String])]
    {
        try await database.pool.read { db in
            try queries.sorted().map { sql in
                let arguments = StatementArguments(
                    Array(repeating: DatabaseValue.null, count: sql.filter { $0 == "?" }.count))
                let details = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments)
                return (sql, details.map { $0["detail"] as String })
            }
        }
    }

    /// A stream page is one query, whatever its size, and reading a note is one for the note
    /// and one for its segments.
    @Test func aStreamPageIsOneQuery() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let statements = Statements()
        let clock = FakeClock(Captures.base)
        let ids = SeededIDGenerator(seed: 62, clock: clock)
        let database = try openStore(
            in: folders.make(), clock: clock, ids: ids, hooks: StoreHooks(statements: { statements.add($0) }))
        let notes = NoteRepository(database: database)
        let captures = Captures(clock: clock, ids: ids, device: database.deviceID)
        for minute in stride(from: 0.0, to: 300, by: 10) {
            _ = try await notes.record(captures.typed("Synthetic \(minute)", from: minute, to: minute + 1))
            _ = try await notes.record(captures.typed("More \(minute)", from: minute + 1.5, to: minute + 2))
        }
        var position: StreamPosition?
        var pages = 0
        repeat {
            statements.clear()
            let page = try await notes.stream(after: position, limit: 7)
            #expect(statements.all.filter(Self.isQuery).count == 1, "One page, one query: \(statements.all)")
            #expect(page.notes.allSatisfy { $0.segments.count == 2 })
            position = page.next
            pages += 1
        } while position != nil
        #expect(pages == 5, "30 notes in pages of 7.")
    }

    /// A statement that reads or changes rows by a condition, which needs an index: not a
    /// trigger's statement, not the store's set-up, and not an insert of values.
    static func isQuery(_ sql: String) -> Bool {
        let head = sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !head.hasPrefix("--") else { return false }
        if head.hasPrefix("SELECT") || head.hasPrefix("WITH") || head.hasPrefix("UPDATE") || head.hasPrefix("DELETE") {
            return true
        }
        return head.hasPrefix("INSERT") && head.contains("SELECT")
    }

    /// Any `Int` is a limit: the largest reads every note in one page, with no page after it.
    @Test func theLargestLimitReadsOnePage() async throws {
        let folders = TemporaryFolders()
        defer { folders.removeAll() }
        let made = try await CopiesTests.make(in: folders.make(), seed: 97)
        let page = try await made.notes.stream(after: nil, limit: .max)
        #expect(page.notes.count == 2)
        #expect(page.next == nil)
        #expect(try await made.notes.search("stamps", limit: .max) == [made.typed.noteID])
        #expect(try await made.notes.changes(after: nil, limit: .max).changes.count == 2)
    }
}
