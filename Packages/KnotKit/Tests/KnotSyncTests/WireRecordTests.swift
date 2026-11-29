import Foundation
import KnotCore
import KnotStore
import KnotTestSupport
import Testing

@testable import KnotSync

@Suite struct WireRecordTests {
    /// record-with-an-unknown-kind
    @Test("record-with-an-unknown-kind", .tags(.named))
    func unknownRecordsAndFieldsRoundTrip() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let date = replica.clock.now()
        let unknown = WireRecord(
            address: WireAddress(zone: .stream, kind: "Future", name: "future-record"),
            fields: ["future": .list([.encryptedString("synthetic"), .int(2)])], systemFields: Data([7]))
        guard case .opaque(let preserved) = try unknown.decode(serverDate: date) else {
            Issue.record("Unknown kind was projected into a known record.")
            return
        }
        #expect(preserved == unknown)
        await sim.cloud.insert(unknown, in: ReplicaSimulation.development)
        try await replica.sync()
        #expect(
            await sim.cloud.records(in: ReplicaSimulation.development)[unknown.address]?.record.fields == unknown.fields
        )
        #expect(try await replica.store.sync.diagnostics().pending == 0)

        let note: NoteID = replica.ids.make()
        var known = try WireRecord(.note(Note(id: note, createdAt: date)))
        known.fields["future"] = .opaque(Data([1, 2, 3, 4]))
        await sim.cloud.insert(known, in: ReplicaSimulation.development)
        try await replica.sync()
        _ = try await replica.notes.setTitle("Synthetic title", of: note, ifRevision: nil)
        try await replica.sync()
        let saved = await sim.cloud.records(in: ReplicaSimulation.development)[known.address]?.record
        #expect(saved?.fields["future"] == known.fields["future"])
        #expect(saved?.fields["title"] == .encryptedString("Synthetic title"))
    }

    /// segment-at-the-size-limit
    @Test("segment-at-the-size-limit", .tags(.named))
    func legalBoundaryAndOversizeIsolation() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let receipt = try await a.capture(String(repeating: "é", count: Limits.segmentTextBytes / 2 - 1))
        let segmentID = try #require(receipt.segmentIDs.first)
        let row = try #require(try await a.notes.segment(segmentID))
        var wire = try WireRecord(.segment(row.segment, assetUpload: nil))
        #expect(wire.fields["text"]?.payloadBytes == Limits.segmentTextBytes - 2)
        wire.fields["future"] = .data(Data(count: WireRecord.recordLimit - wire.recordBytes - "future".utf8.count))
        #expect(wire.recordBytes == WireRecord.recordLimit)
        await sim.cloud.insert(wire, in: ReplicaSimulation.development)
        try await a.sync()
        #expect(try await a.store.sync.diagnostics().recordTooLarge == 0)

        // The edit changes textOrigin from "typed" to "edited", adding a byte.
        let boundaryText = String(repeating: "x", count: Limits.segmentTextBytes - 3)
        try await a.edit(segmentID, boundaryText)
        try await a.sync()
        let saved = try #require(
            await sim.cloud.records(in: ReplicaSimulation.development)[wire.address]?.record)
        #expect(saved.recordBytes == WireRecord.recordLimit)
        #expect(saved.fields["future"] == wire.fields["future"])
        #expect(saved.fields["text"] == .encryptedString(boundaryText))

        try await a.edit(segmentID, String(repeating: "x", count: Limits.segmentTextBytes))
        try await a.sync()
        #expect(try await a.store.sync.diagnostics().recordTooLarge == 1)
        #expect(await sim.cloud.records(in: ReplicaSimulation.development)[wire.address]?.record == saved)
    }

    @Test func metadataAndExactDurationRoundTrip() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let date = a.clock.now()
        let voice = try Segment(
            id: a.ids.make(), noteID: a.ids.make(), kind: .voice, noteGeneration: 2, origin: .cli, startedAt: date,
            endedAt: date, text: "Synthetic clean", textOrigin: .cleaned, rawTranscript: "Synthetic raw",
            transcription: .init(engine: "synthetic engine", locale: "en_GB", osBuild: "synthetic build"),
            cleanup: .init(osBuild: "synthetic cleanup"), processingOwner: a.ids.make(), ownerGeneration: 7,
            state: .voice(.ready), assetID: a.ids.make(),
            duration: Duration(secondsComponent: 5, attosecondsComponent: 123_456_789))
        var segment = voice
        segment.recordingEnding = .interrupted
        let encoded = try WireRecord(.segment(segment, assetUpload: .uploading), systemFields: Data([1]))
        #expect(encoded.fields["duration"] == .string("5,123456789"))
        #expect(encoded.fields["recordingEnding"] == .string("interrupted"))
        #expect(encoded.fields["text"] == .encryptedString(voice.text))
        #expect(encoded.fields["rawTranscript"] == .encryptedString("Synthetic raw"))
        #expect(encoded.fields["note"] == .reference(.note(voice.noteID)))
        guard case .value(let decoded) = try encoded.decode(serverDate: date) else {
            Issue.record("Known segment did not decode.")
            return
        }
        #expect(decoded.value == .segment(segment, assetUpload: .uploading))
        segment.piece = 1
        segment.pieceOf = voice.id
        #expect(try WireRecord(.segment(segment, assetUpload: nil)).fields["recordingEnding"] == nil)

        var old = encoded
        old.fields.removeValue(forKey: "piece")
        guard case .value(let oldRecord) = try old.decode(serverDate: date) else {
            Issue.record("Old segment did not decode.")
            return
        }
        #expect(oldRecord.value == decoded.value)
    }
}

extension WireRecordTests {
    @Test func assetMetadataAndFileSurviveMappingWithoutEnteringStream() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let a = try sim.replica(0)
        let asset = Asset(
            id: a.ids.make(), segmentID: a.ids.make(), kind: .audio, byteCount: 20_000_000,
            sha256: String(repeating: "a", count: 64), availability: .remote, upload: .published)
        var wire = try WireRecord(.asset(asset), systemFields: Data([1]))
        let metadataSize = wire.fieldBytes
        let handle: AssetID = a.ids.make()
        wire.fields["file"] = .asset(handle.uuid)
        #expect(wire.address.zone == .attachments)
        #expect(wire.fieldBytes == metadataSize + 16)
        guard case .value(let record) = try wire.decode(serverDate: a.clock.now()) else {
            Issue.record("Asset metadata did not map to a store value.")
            return
        }
        #expect(record.value == .asset(asset))
        #expect(
            try WireRecord(record.value, systemFields: record.systemFields, opaqueFields: record.opaqueFields) == wire)
        await sim.cloud.insert(wire, in: ReplicaSimulation.development)
        try await a.sync()
        #expect(try await a.store.sync.diagnostics().synced == 0)
    }

    @Test func onlyThreeSettingsCanEnterStream() throws {
        let accepted = Set(SettingKey.allCases.filter { WireRecord.syncedSetting($0.rawValue) != nil })
        #expect(accepted.map(\.rawValue).sorted() == ["append_window", "cleanup_enabled", "english_variant"])
        for key in SettingKey.allCases where !accepted.contains(key) {
            #expect(throws: KnotError.self) { try WireRecord(.setting(key, value: "synthetic")) }
        }
    }
}
