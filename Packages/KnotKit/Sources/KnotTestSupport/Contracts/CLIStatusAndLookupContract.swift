import Foundation
import KnotCore
import KnotFakes
import Testing

extension NoteStoreContract {
    /// Run these checks on stores that supply the command line's status and ID lookup.
    public static let cliStatusAndLookupChecks: [Check] = [
        Check(name: "cli-store-metadata", run: readsStoreMetadata),
        Check(name: "cli-id-lookup", run: matchesIDs),
        Check(name: "cli-deleted-id-lookup", run: matchesUntilPurged),
        Check(name: "cli-placement-window", run: forecastsWindow),
        Check(name: "cli-placement-open-capture", run: forecastsOpenCapture),
        Check(name: "cli-placement-closed-or-off", run: forecastsClosedOrOff),
    ]

    private static func readsStoreMetadata(_ make: NoteStoreFactory) async throws {
        let h = await Harness(make)
        let cursor = try await h.store.cursor()
        let metadata = try await h.store.storeMetadata()
        #expect(metadata.deviceID == h.device)
        #expect(metadata.schemaVersion > 0)
        #expect(metadata.lastSyncedAt == nil)
        #expect(try await h.store.cursor() == cursor)
    }

    private static func matchesIDs(_ make: NoteStoreFactory) async throws {
        let lower = "00000000-0000-7000-8000-0001abcd1234"
        let higher = "00000000-0000-7000-8000-0002abcd1234"
        let device: DeviceID = Harness.fixedID(1)
        let records = try [higher, lower].map { text in
            let noteID = try #require(NoteID(text))
            let segment = try Build.typed(
                SegmentID(noteID), in: noteID, from: Harness.base, text: "Synthetic text", origin: .device(device))
            return Harness.seed(Build.note(noteID, at: Harness.base), [segment])
        }
        let h = await Harness(make, device: device, seed: records)
        let noteIDs = records.reversed().map(\.note.id)
        let segmentIDs = noteIDs.map { SegmentID($0) }

        for query in [lower, lower.uppercased(), "1ABCD1234", "8000-0001abcd1234"] {
            #expect(try await h.store.findNote(endingWith: query) == .unique(noteIDs[0]))
            #expect(try await h.store.findSegment(endingWith: query) == .unique(segmentIDs[0]))
        }
        #expect(try await h.store.findNote(endingWith: "ABCD1234") == .ambiguous(noteIDs))
        #expect(try await h.store.findSegment(endingWith: "ABCD1234") == .ambiguous(segmentIDs))
        for query in ["bcd1234", " abcd1234", "abcd1234\n", "80000001abcd1234", "deadbeef", "éabcd1234", "0" + lower] {
            #expect(try await h.store.findNote(endingWith: query) == .notFound)
            #expect(try await h.store.findSegment(endingWith: query) == .notFound)
        }
    }

    private static func matchesUntilPurged(_ make: NoteStoreFactory) async throws {
        let h = await Harness(make)
        let note = try await h.store.record(h.typed("Deleted note", from: 0, to: 1))
        let firstSegment = try #require(note.segmentIDs.first)
        let other = try await h.store.record(h.typed("Deleted segment", from: 1, to: 2, placement: .newNote))
        let deletedSegment = try #require(other.segmentIDs.first)
        _ = try await h.store.record(
            h.typed("Live sibling", from: 2, to: 3, placement: .named(other.noteID)))

        _ = try await h.store.delete(.note(note.noteID))
        _ = try await h.store.delete(.segment(deletedSegment))
        let cursor = try await h.store.cursor()
        let noteQuery = String(note.noteID.description.suffix(8))
        let firstQuery = String(firstSegment.description.suffix(8))
        let deletedQuery = String(deletedSegment.description.suffix(8))
        #expect(try await h.store.findNote(endingWith: noteQuery) == .unique(note.noteID))
        #expect(try await h.store.findSegment(endingWith: firstQuery) == .unique(firstSegment))
        #expect(try await h.store.findSegment(endingWith: deletedQuery) == .unique(deletedSegment))
        #expect(try await h.store.cursor() == cursor)

        h.clock.advance(by: 31 * 86_400)
        _ = try await h.store.purge(before: h.at(4))
        #expect(try await h.store.findNote(endingWith: noteQuery) == .notFound)
        #expect(try await h.store.findSegment(endingWith: firstQuery) == .notFound)
        #expect(try await h.store.findSegment(endingWith: deletedQuery) == .notFound)
        #expect(try await h.store.findNote(endingWith: other.noteID.description) == .unique(other.noteID))
    }

    private static func forecastsWindow(_ make: NoteStoreFactory) async throws {
        let h = await Harness(make)
        let receipt = try await h.store.record(h.typed("Finished capture", from: 0, to: 1))
        let cursor = try await h.store.cursor()
        #expect(
            try await cliForecast(h, at: 2)
                == PlacementForecast(
                    decision: .join(receipt.noteID, .insideWindow), closesAt: h.at(6)))
        #expect(try await cliForecast(h, at: 6) == PlacementForecast(decision: .newNote(.outsideWindow)))
        #expect(try await h.store.cursor() == cursor)
    }

    private static func forecastsOpenCapture(_ make: NoteStoreFactory) async throws {
        let h = await Harness(make)
        let draft = h.typedDraft("Still typing", at: 0)
        let receipt = try await h.store.record(draft)
        let cursor = try await h.store.cursor()
        #expect(
            try await cliForecast(h, at: 10)
                == PlacementForecast(
                    decision: .join(receipt.noteID, .insideWindow), heldOpenByCapture: true))
        #expect(try await h.store.openCaptures().map(\.id) == [draft.id])
        #expect(try await h.store.cursor() == cursor)
    }

    private static func forecastsClosedOrOff(_ make: NoteStoreFactory) async throws {
        let disabled = await Harness(make, window: .off)
        _ = try await disabled.store.record(disabled.typed("Finished capture", from: 0, to: 1))
        #expect(
            try await cliForecast(disabled, at: 2)
                == PlacementForecast(decision: .newNote(.appendingOff), appendWindow: .off))

        let noteID: NoteID = Harness.fixedID(10)
        var note = Build.note(noteID, at: Harness.base)
        note.closedAt = disabled.at(2)
        let segment = try Build.typed(
            Harness.fixedID(11), in: noteID, from: Harness.base, text: "Closed note", origin: .device(disabled.device))
        let closed = await Harness(make, device: disabled.device, seed: [Harness.seed(note, [segment])])
        #expect(try await cliForecast(closed, at: 3) == PlacementForecast(decision: .newNote(.latestNoteClosed)))
    }

    private static func cliForecast(_ h: Harness, at minute: Double) async throws -> PlacementForecast {
        let request = AppendRequest(startedAt: h.at(minute), source: .cli)
        let result = try await h.store.predictPlacementForecast(request, kind: .typed, surface: .commandLine)
        #expect(result.decision == (try await h.store.predictPlacement(request, kind: .typed, surface: .commandLine)))
        return result
    }
}
