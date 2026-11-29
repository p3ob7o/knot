import Foundation
import KnotCore
import KnotFakes
import KnotStore
import Testing

@testable import KnotSync

struct Replica: Sendable {
    let store: OpenedStore
    let clock: FakeClock
    let ids: SeededIDGenerator
    let transport: SimulatedTransport
    let core: SyncCore

    init(root: URL, seed: UInt64, transport: SimulatedTransport, install: FakeInstallIdentity, clock: FakeClock) throws
    {
        self.clock = clock
        ids = SeededIDGenerator(seed: seed, clock: clock)
        self.transport = transport
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try OpenedStore.open(
            locations: .testing(root: root), role: .app, settingsSuite: root.appending(path: "settings").path,
            clock: clock, ids: ids, installIdentity: install)
        core = SyncCore(repository: store.sync, transport: transport, clock: clock)
    }

    var notes: NoteRepository { store.notes }

    func capture(_ text: String, placement: CapturePlacement = .newNote) async throws -> CaptureReceipt {
        let now = clock.now()
        return try await notes.record(
            NewCapture(
                id: ids.make(), kind: .typed,
                origin: CaptureOrigin(source: .device(store.database.deviceID), surface: .app),
                launchID: ids.make(), placement: placement, startedAt: now, endedAt: now, body: .text(text), revision: 1
            ))
    }

    func edit(_ segment: SegmentID, _ text: String) async throws {
        _ = try await notes.replaceText(TextReplacement(segment: segment, text: text, origin: .edited, writer: .app))
    }

    func status() async -> SyncStatus? {
        var iterator = core.statusUpdates().makeAsyncIterator()
        return await iterator.next()
    }

    func sync() async throws {
        await core.start()
        try await core.syncNow()
    }

    func fence() async throws -> SyncGeneration { try #require(await core.generation) }
}

struct ReplicaSimulation {
    static let development = SyncDestination(account: "synthetic-account", environment: .development)
    static let production = SyncDestination(account: "synthetic-account", environment: .production)
    let cloud = SimulatedCloud()
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "knot-sync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func close() { try? FileManager.default.removeItem(at: root) }

    func replica(
        _ number: Int, install: FakeInstallIdentity = FakeInstallIdentity(), in location: URL? = nil
    ) throws -> Replica {
        try Replica(
            root: location ?? root.appending(path: "replica-\(number)"), seed: UInt64(100 + number),
            transport: SimulatedTransport(cloud, destination: Self.development),
            install: install, clock: FakeClock(SimulatedCloud.epoch))
    }

    func capturePair(_ replica: Replica) async throws -> (note: NoteID, segment: SegmentID) {
        let first = try await replica.capture("Keep this segment")
        replica.clock.advance(by: 1)
        let second = try await replica.capture("Move this segment", placement: .window)
        #expect(first.noteID == second.noteID)
        return (first.noteID, try #require(second.segmentIDs.first))
    }

    /// Bring each interleaving to quiescence, including uploads the merge generated.
    func converge(_ replicas: [Replica], destination: SyncDestination = development) async throws {
        for _ in 0..<10 {
            let before = await cloud.records(in: destination)
            var pending = 0
            for replica in replicas {
                do {
                    try await replica.sync()
                } catch let error as KnotError where error.code == KnotError.syncServerRecordChanged.code {
                    // A staged server change becomes the base of the next attempt.
                }
                pending += try await replica.store.sync.diagnostics().pending
            }
            if pending == 0, await cloud.records(in: destination) == before { return }
        }
        Issue.record("Replicas did not quiesce in ten passes.")
    }

    func checkInvariants(
        _ replicas: [Replica], destination: SyncDestination = development,
        concurrentEdits: [SegmentID: Set<String>] = [:], excludingPurged: Set<WireAddress> = []
    ) async throws {
        let remote = await cloud.records(in: destination)
        let known = remote.keys.filter { $0.kind == "Note" || $0.kind == "Segment" }
        let acknowledged = await cloud.acknowledged().filter { $0.kind == "Segment" || $0.kind == "Note" }
        #expect(acknowledged.subtracting(excludingPurged).isSubset(of: Set(known)))

        for replica in replicas {
            var expectedVisible: Set<NoteID> = []
            var placed: Set<SegmentID> = []
            for key in known where key.kind == "Note" {
                let id = try #require(NoteID(key.name))
                let row = try #require(try await replica.notes.note(id))
                let encoded = try WireRecord(.note(row.note))
                #expect(encoded.fields == remote[key]?.record.fields)
                if row.note.deletedAt == nil && !row.liveSegments.isEmpty { expectedVisible.insert(id) }
                for segment in row.segments {
                    #expect(segment.noteID == id)
                    #expect(placed.insert(segment.id).inserted)
                    if let deleted = row.note.deletedAt, segment.deletedAt == nil {
                        #expect(segment.startedAt <= deleted)
                    }
                    if let source = segment.conflictOf {
                        #expect(concurrentEdits[source]?.contains(segment.text) == true)
                    }
                }
            }
            for key in known where key.kind == "Segment" {
                let id = try #require(SegmentID(key.name))
                let row = try #require(try await replica.notes.segment(id))
                let remoteRecord = try #require(remote[key]?.record)
                let upload: AssetUpload?
                if case .string(let raw) = remoteRecord.fields["assetUpload"] {
                    upload = AssetUpload(rawValue: raw)
                } else {
                    upload = nil
                }
                let encoded = try WireRecord(.segment(row.segment, assetUpload: upload))
                #expect(encoded.fields == remoteRecord.fields)
            }
            #expect(placed == Set(known.filter { $0.kind == "Segment" }.compactMap { SegmentID($0.name) }))
            let visible = try await replica.notes.stream(after: nil, limit: 100).notes
            #expect(Set(visible.map(\.note.id)) == expectedVisible)
            #expect(visible.allSatisfy { !$0.liveSegments.isEmpty })

            let cursor = try await replica.notes.cursor()
            let prior = try await replica.store.sync.diagnostics()
            await replica.transport.replayNextFetch()
            try await replica.sync()
            #expect(try await replica.notes.cursor() == cursor)
            #expect(try await replica.store.sync.diagnostics().pending == prior.pending)
        }
    }
}

struct SimulationRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var bits = state
        bits = (bits ^ (bits >> 30)) &* 0xBF58_476D_1CE4_E5B9
        bits = (bits ^ (bits >> 27)) &* 0x94D0_49BB_1331_11EB
        return bits ^ (bits >> 31)
    }
}
