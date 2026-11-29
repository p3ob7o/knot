import Foundation
import KnotAgent
import KnotCore
import Testing

@Suite struct ExportCommandTests {
    @Test(arguments: StoreBackend.allCases)
    func previewRefusesMissingAndUnreadableFilesUnlessAskedToSkip(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let missing = try await recordFile(.audio, in: session, bytes: nil)
            let unreadable = try await recordFile(.audio, in: session, bytes: Data("Synthetic sound".utf8))
            let file = try #require(unreadable.file)
            // A directory at the file's place cannot be read even by a privileged test runner.
            try FileManager.default.removeItem(at: file.url)
            try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: false)
            let drawing = try await recordFile(.ink, in: session, bytes: Data("Synthetic drawing".utf8))

            let denied = await session.run(["export", "--json"])
            #expect(denied.status == .incomplete && denied.output.isEmpty)
            #expect(denied.errors.contains(#""code":"export_missing_assets""#))
            #expect(denied.errors.contains(#""written":"nothing""#))
            #expect(denied.errors.contains("not_on_this_device") && denied.errors.contains("unreadable"))
            #expect(
                denied.errors.contains(missing.asset.description)
                    && denied.errors.contains(unreadable.asset.description))
            #expect(denied.errors.split(separator: "\n").count == 1)

            var context = session.context()
            context.timeZone = try #require(TimeZone(secondsFromGMT: -12 * 3600))
            let skipped = await session.run(["export", "--skip-missing", "--json"], in: context)
            #expect(skipped.status == .done, "\(skipped.errors)")
            let records = try decode(skipped.output)
            #expect(records.last?["type"] as? String == "complete")
            #expect(records.last?["files"] as? Int == 4)
            let attachment = records.first { ($0["path"] as? String)?.contains(drawing.asset.description) == true }
            #expect(attachment?["base64"] as? String == Data("Synthetic drawing".utf8).base64EncodedString())
            #expect(records.contains { ($0["path"] as? String)?.hasPrefix("2026-11-17") == true })
            #expect(skipped.errors.contains("drawing_data_written"))
            #expect(skipped.errors.contains("not_on_this_device") && skipped.errors.contains("unreadable"))
        }
    }

    @Test(arguments: StoreBackend.allCases)
    func aFileVanishingAfterPreviewIsIncompleteEvenWhenSkipping(_ backend: StoreBackend) async throws {
        try await TestSession.withStore(backend) { session in
            let fixture = try await recordFile(.ink, in: session, bytes: Data("Synthetic drawing".utf8))
            let file = try #require(fixture.file)
            let assets = DisappearingFile(file: file)
            let result = await session.run(
                ["export", "--skip-missing", "--json"], in: session.context(assets: assets))
            #expect(result.status == .incomplete)
            #expect(result.errors.contains(#""code":"export_became_incomplete""#))
            #expect(result.errors.contains(#""written":"kept_up_to_failure""#))
            #expect(result.errors.contains("not_on_this_device"))
            let records = try decode(result.output)
            #expect(records.count == 1 && records.first?["type"] as? String == "file")
            #expect((records.first?["path"] as? String)?.hasSuffix(".md") == true)
        }
    }

    private func decode(_ lines: String) throws -> [[String: Any]] {
        try lines.split(separator: "\n").map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    private func recordFile(
        _ kind: AssetKind, in session: TestSession, bytes: Data?
    ) async throws -> (asset: AssetID, file: StoredFile?) {
        let capture: CaptureID = session.ids.make()
        let id: AssetID = session.ids.make()
        let file: StoredFile?
        if let bytes {
            file = try await session.assets.place(bytes, as: id, kind: kind)
        } else {
            file = nil
        }
        session.clock.advance(by: 60)
        let at = session.clock.now()
        let asset = Asset(
            id: id, segmentID: SegmentID(capture), kind: kind, byteCount: file?.byteCount ?? 1024,
            sha256: file?.sha256 ?? String(repeating: "b", count: 64), availability: file == nil ? .remote : .local)
        _ = try await session.notes.record(
            NewCapture(
                id: capture, kind: kind == .ink ? .ink : .voice,
                origin: CaptureOrigin(source: .device(session.device), surface: .macWindow), launchID: session.launch,
                placement: .newNote, startedAt: at, endedAt: at,
                body: .file(asset, duration: kind == .ink ? nil : .seconds(1))))
        return (id, file)
    }
}

private actor DisappearingFile: AssetStore {
    let file: StoredFile
    var read = false

    init(file: StoredFile) { self.file = file }

    func find(_ asset: AssetID, kind: AssetKind) throws(KnotError) -> StoredFile? {
        guard asset == file.asset, kind == file.kind else { return nil }
        defer { read = true }
        if read { try? FileManager.default.removeItem(at: file.url) }
        return file
    }

    func place(_ data: Data, as asset: AssetID, kind: AssetKind) throws(KnotError) -> StoredFile {
        throw KnotError.portUnavailable
    }

    func move(_ source: URL, as asset: AssetID, kind: AssetKind) throws(KnotError) -> StoredFile {
        throw KnotError.portUnavailable
    }

    func verify(_ asset: AssetID, kind: AssetKind, sha256: String) throws(KnotError) {
        throw KnotError.portUnavailable
    }

    func remove(_ asset: AssetID, kind: AssetKind) throws(KnotError) {
        throw KnotError.portUnavailable
    }
}
