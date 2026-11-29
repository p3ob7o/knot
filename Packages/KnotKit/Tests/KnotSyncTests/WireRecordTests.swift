import CloudKit
import Foundation
import KnotCore
import KnotFakes
import KnotStore
import KnotTestSupport
import Testing

@testable import KnotSync

@Suite struct WireRecordTests {
    /// record-with-an-unknown-kind
    @Test("record-with-an-unknown-kind", .tags(.named))
    func unknownRecordSurvivesRestartAndZoneReplacement() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let install = FakeInstallIdentity()
        let original = try sim.replica(0, install: install)
        let destination = ReplicaSimulation.development
        let unknown = WireRecord(
            address: WireAddress(zone: .stream, kind: "Future", name: "future-record"),
            fields: [
                "future": .list([.encryptedString("synthetic"), .int(2), .data(Data([7]))]),
                "link": .reference(WireReference(name: "target", zone: "Stream", action: 1)),
            ])
        await sim.cloud.insert(unknown, in: destination)
        let firstSave = try #require(await sim.cloud.records(in: destination)[unknown.address])
        try await original.sync()
        let key = unknown.address.opaqueKey
        let cached = try #require(try await original.store.sync.opaqueRecord(key, generation: original.fence()))
        #expect(try WireRecord(opaque: cached) == firstSave.record)
        #expect(try JSONDecoder().decode([String: WireField].self, from: cached.payload) == unknown.fields)
        #expect(try await original.store.sync.diagnostics().pending == 0)

        await original.core.stop()
        try original.store.database.close()
        let replica = try sim.replica(0, install: install)
        try await replica.sync()
        #expect(await replica.transport.operations() == [.fetch(inventory: false)])
        let reopened = try #require(try await replica.store.sync.opaqueRecord(key, generation: replica.fence()))
        #expect(reopened.payload == cached.payload)
        #expect(reopened.systemFields == cached.systemFields)

        let identity = await sim.cloud.observe(destination)
        await sim.cloud.removeStream(destination, reason: .deleted)
        _ = await sim.cloud.create(destination)
        #expect(await sim.cloud.observe(destination) != identity)
        try await replica.sync()
        #expect(await replica.status() == .paused(.zoneRemoved(.deleted)))
        #expect(await sim.cloud.records(in: destination)[unknown.address] == nil)
        await replica.core.answer(.zoneRemoved(.deleted), .upload)
        let pending = try #require(try await replica.store.sync.opaqueRecord(key, generation: replica.fence()))
        #expect(pending.payload == cached.payload)
        #expect(pending.systemFields == nil && pending.pendingVersion != nil)
        try await replica.sync()
        let uploaded = try #require(await sim.cloud.records(in: destination)[unknown.address])
        #expect(uploaded.record.fields == unknown.fields)
        #expect(uploaded.record.systemFields != firstSave.record.systemFields)
        let acknowledged = try #require(try await replica.store.sync.opaqueRecord(key, generation: replica.fence()))
        #expect(try WireRecord(opaque: acknowledged) == uploaded.record)
        #expect(acknowledged.pendingVersion == nil)
        #expect(try await replica.store.sync.diagnostics().pending == 0)
    }

    @Test func unknownRecordMovesOnlyAfterAccountConsent() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let source = ReplicaSimulation.development
        let target = SyncDestination(account: "synthetic-other-account", environment: .development)
        let unknown = WireRecord(address: WireAddress(zone: .stream, kind: "Future", name: "empty-record"), fields: [:])
        await sim.cloud.insert(unknown, in: source)
        try await replica.sync()
        let old = try #require(await sim.cloud.records(in: source)[unknown.address])
        await replica.transport.changeDestination(target)
        try await replica.sync()
        #expect(await replica.status() == .paused(.accountChanged))
        #expect(await sim.cloud.records(in: target).isEmpty)
        await replica.core.answer(.accountChanged, .upload)
        try await replica.sync()
        let new = try #require(await sim.cloud.records(in: target)[unknown.address])
        #expect(new.record.fields == unknown.fields)
        #expect(new.record.systemFields != old.record.systemFields)
        #expect(await sim.cloud.records(in: source)[unknown.address] == old)
        #expect(try await replica.store.sync.diagnostics().pending == 0)

        await replica.transport.changeDestination(source)
        try await replica.sync()
        #expect(await replica.status() == .paused(.accountChanged))
        await replica.core.answer(.accountChanged, .upload)
        let before = await replica.transport.operations().count
        try await replica.sync()
        #expect(
            Array(await replica.transport.operations().dropFirst(before)) == [
                .fetch(inventory: false), .send(1), .fetch(inventory: true),
            ])
        let retained = try #require(
            try await replica.store.sync.opaqueRecord(unknown.address.opaqueKey, generation: replica.fence()))
        #expect(try WireRecord(opaque: retained) == old.record)
        #expect(await sim.cloud.records(in: source)[unknown.address] == old)
        #expect(try await replica.store.sync.diagnostics().pending == 0)
    }

    @Test(arguments: [false, true])
    func unknownRecordDeletionSettlesAndCannotBeReplayed(inventory: Bool) async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let destination = ReplicaSimulation.development
        let record = WireRecord(
            address: WireAddress(zone: .stream, kind: "Future", name: "deleted-record"),
            fields: ["value": .data(Data([1, 2, 3]))])
        await sim.cloud.insert(record, in: destination)
        try await replica.sync()
        let saved = try #require(await sim.cloud.records(in: destination)[record.address])
        await sim.cloud.advance(days: 31)
        await sim.cloud.purge([record.address], in: destination, keepHistory: !inventory)
        if inventory { replica.clock.advance(by: 31 * 86_400) }
        try await replica.sync()
        #expect(await replica.transport.operations().last == .fetch(inventory: inventory))
        #expect(try await replica.store.sync.opaqueRecord(record.address.opaqueKey, generation: replica.fence()) == nil)
        await replica.transport.replay(saved)
        try await replica.sync()
        #expect(try await replica.store.sync.opaqueRecord(record.address.opaqueKey, generation: replica.fence()) == nil)
        #expect(try await replica.store.sync.diagnostics().pending == 0)
    }

    @Test func unknownFieldsOnKnownRecordsRoundTrip() async throws {
        let sim = try ReplicaSimulation()
        defer { sim.close() }
        let replica = try sim.replica(0)
        let note: NoteID = replica.ids.make()
        var known = try WireRecord(.note(Note(id: note, createdAt: replica.clock.now())))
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
        #expect(try await a.store.sync.sendableWorkCount() == 0)
        #expect(await a.core.recentOversize?.context.noteID == receipt.noteID)
        #expect(await a.core.recentOversize?.context.segmentID == segmentID)
        #expect(await sim.cloud.records(in: ReplicaSimulation.development)[wire.address]?.record == saved)
    }

    @Test func cloudNotePreservesEncryptedAndOpaqueFieldsAndIgnoresFutureFile() throws {
        let date = Date(timeIntervalSinceReferenceDate: 850)
        var note = Note(id: NoteID(uuid: UUID()), createdAt: date)
        try note.setTitle("Synthetic title", origin: .user, at: date)
        var wire = try WireRecord(.note(note))
        wire.fields["futureData"] = .data(Data([1, 2]))
        let record = try wire.cloudRecord()
        record["futureAsset"] = CKAsset(fileURL: URL(filePath: "/synthetic-staging-never-opened"))
        let mapped = try WireRecord(cloud: record)
        #expect(mapped.fields == wire.fields)
        record["futureEmptyList"] = NSArray()
        var rebuilt = try WireRecord(cloud: record)
        let saved = try rebuilt.cloudRecord()
        #expect((saved["futureEmptyList"] as? NSArray)?.count == 0)
        #expect(saved.encryptedValues["title"] as? String == "Synthetic title")
        #expect(!saved.changedKeys().contains("futureAsset"))
        #expect(saved["futureData"] as? Data == Data([1, 2]))

        // A replacement zone gets a fresh record without the old system fields.
        // An unknown file cannot be reconstructed from its temporary CloudKit URL.
        rebuilt.systemFields = nil
        let replacement = try rebuilt.cloudRecord()
        #expect(replacement["futureAsset"] == nil)
        #expect((replacement["futureEmptyList"] as? NSArray)?.count == 0)
        #expect(replacement["futureData"] as? Data == Data([1, 2]))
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
        let cloudVoice = try WireRecord(.segment(segment, assetUpload: .uploading)).cloudRecord()
        let rebuiltVoice = try WireRecord(cloud: cloudVoice)
        #expect(rebuiltVoice.fields["recordingEnding"] == .string("interrupted"))
        #expect(rebuiltVoice.fields["text"] == .encryptedString(voice.text))
        #expect(rebuiltVoice.fields["rawTranscript"] == .encryptedString("Synthetic raw"))
        segment.piece = 1
        segment.pieceOf = voice.id
        segment.conflictOf = voice.id
        let continuation = try WireRecord(.segment(segment, assetUpload: nil)).cloudRecord()
        let rebuilt = try WireRecord(cloud: continuation)
        #expect(rebuilt.fields["piece"] == .int(1))
        #expect(rebuilt.fields["pieceOf"] == .string(voice.id.description))
        #expect(rebuilt.fields["conflictOf"] == .string(voice.id.description))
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
