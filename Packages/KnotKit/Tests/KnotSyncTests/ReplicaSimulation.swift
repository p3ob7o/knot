import Foundation
import GRDB
import KnotCore
import KnotFakes
import Testing

@testable import KnotStore
@testable import KnotSync

actor CaptureAcknowledgements {
    private(set) var keys: Set<WireAddress> = []

    func record(_ receipt: CaptureReceipt) {
        keys.insert(WireAddress(.note, receipt.noteID.description))
        keys.formUnion(receipt.segmentIDs.map { WireAddress(.segment, $0.description) })
    }
}

struct Replica: Sendable {
    let store: OpenedStore
    let clock: FakeClock
    let ids: SeededIDGenerator
    let transport: SimulatedTransport
    let core: SyncCore
    let acknowledgements: CaptureAcknowledgements

    init(
        root: URL, seed: UInt64, transport: SimulatedTransport, install: FakeInstallIdentity,
        clock: FakeClock, acknowledgements: CaptureAcknowledgements, log: KnotLog
    ) throws {
        self.clock = clock
        self.acknowledgements = acknowledgements
        ids = SeededIDGenerator(seed: seed, clock: clock)
        self.transport = transport
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try OpenedStore.open(
            locations: .testing(root: root), role: .app, settingsSuite: root.appending(path: "settings").path,
            clock: clock, ids: ids, installIdentity: install)
        core = SyncCore(
            repository: store.sync, transport: transport, clock: clock, updates: SyncStatusUpdates(log: log))
    }

    var notes: NoteRepository { store.notes }

    func capture(_ text: String, placement: CapturePlacement = .newNote) async throws(KnotError) -> CaptureReceipt {
        let now = clock.now()
        let receipt = try await notes.record(
            NewCapture(
                id: ids.make(), kind: .typed,
                origin: CaptureOrigin(source: .device(store.database.deviceID), surface: .app),
                launchID: ids.make(), placement: placement, startedAt: now, endedAt: now, body: .text(text), revision: 1
            ))
        await acknowledgements.record(receipt)
        return receipt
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
    let acknowledgements = CaptureAcknowledgements()
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "knot-sync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func close() { try? FileManager.default.removeItem(at: root) }

    func replica(
        _ number: Int, install: FakeInstallIdentity = FakeInstallIdentity(), in location: URL? = nil,
        log: KnotLog = KnotLog(.sync)
    ) throws -> Replica {
        try Replica(
            root: location ?? root.appending(path: "replica-\(number)"), seed: UInt64(100 + number),
            transport: SimulatedTransport(cloud, destination: Self.development),
            install: install, clock: FakeClock(SimulatedCloud.epoch), acknowledgements: acknowledgements, log: log)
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
        concurrentEdits: [SegmentID: Set<String>] = [:], excludingPurged: Set<WireAddress> = [],
        localOnlyEmptyNotes: Set<NoteID> = []
    ) async throws {
        let remote = await cloud.records(in: destination)
        // Replicas can physically collect a server purge at different times.
        let tombstones = excludingPurged.subtracting(remote.keys)
        let localOnly = tombstones.union(localOnlyEmptyNotes.map { WireAddress(.note, $0.description) })
        let baseline = try await replicas.first?.snapshot().filter { !localOnly.contains($0.key) }
        let replayedDeletions = await cloud.hardDeletionCount(in: destination)
        let acknowledged = await acknowledgements.keys.subtracting(excludingPurged)
        #expect(acknowledged.isSubset(of: Set(remote.keys)))

        for replica in replicas {
            let snapshot = try await replica.snapshot()
            #expect(snapshot.filter { !localOnly.contains($0.key) } == baseline)
            for address in tombstones where snapshot[address] != nil {
                #expect(snapshot[address]?["deletedAt"] != nil)
            }
            for id in localOnlyEmptyNotes {
                #expect(remote[WireAddress(.note, id.description)] == nil)
                if let row = try await replica.notes.note(id) {
                    #expect(row.liveSegments.isEmpty)
                    #expect(!row.isShown)
                }
            }
            #expect(acknowledged.isSubset(of: Set(snapshot.keys)))
            var expectedVisible: Set<NoteID> = []
            var placed: Set<SegmentID> = []
            for (address, fields) in snapshot where address.kind == "Note" {
                let id = try #require(NoteID(address.name))
                let row = try #require(try await replica.notes.note(id))
                if let record = remote[address] { #expect(fields == record.record.fields) }
                if row.note.deletedAt == nil && !row.liveSegments.isEmpty { expectedVisible.insert(id) }
                for segment in row.segments {
                    #expect(segment.noteID == id)
                    #expect(placed.insert(segment.id).inserted)
                    if let deleted = row.note.deletedAt, segment.deletedAt == nil {
                        #expect(segment.startedAt <= deleted)
                    }
                    if let source = segment.conflictOf {
                        let authors = concurrentEdits[source] ?? []
                        #expect(authors.count >= 2 && authors.contains(segment.text))
                    }
                }
            }
            for (address, save) in remote where address.storeKey != nil {
                #expect(snapshot[address] == save.record.fields)
            }
            #expect(placed == Set(snapshot.keys.filter { $0.kind == "Segment" }.compactMap { SegmentID($0.name) }))
            let visible = try await replica.notes.stream(after: nil, limit: 100).notes
            #expect(Set(visible.map(\.note.id)) == expectedVisible)
            #expect(visible.allSatisfy { !$0.liveSegments.isEmpty })

            let cursor = try await replica.notes.cursor()
            let prior = try await replica.store.sync.diagnostics()
            #expect(prior.pending == 0)
            let delivered = await replica.transport.deletionsDelivered
            await replica.transport.replayNextFetch()
            try await replica.sync()
            #expect(await replica.transport.deletionsDelivered - delivered == replayedDeletions)
            #expect(try await replica.snapshot() == snapshot)
            #expect(try await replica.notes.cursor() == cursor)
            #expect(try await replica.store.sync.diagnostics().pending == prior.pending)
        }
    }
}

extension Replica {
    /// Enumerate the local projection independently of the server, including empty and deleted notes.
    func snapshot() async throws -> [WireAddress: [String: WireField]] {
        try await notes.read { tx in
            let noteIDs = try String.fetchAll(tx.db, sql: "SELECT id FROM note")
            let segmentIDs = try String.fetchAll(tx.db, sql: "SELECT id FROM segment")
            let keys =
                noteIDs.map { SyncRecordKey(.note, $0) }
                + segmentIDs.map { SyncRecordKey(.segment, $0) }
                + SettingKey.allCases.filter { $0.scope == .synced }.map { SyncRecordKey(.setting, $0.rawValue) }
            var result: [WireAddress: [String: WireField]] = [:]
            for key in keys {
                if let value = try tx.syncValue(key) {
                    let record = try WireRecord(value)
                    result[record.address] = record.fields
                }
            }
            return result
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
