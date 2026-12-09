import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotLink

/// Every log line about a capture carries its capture ID (AGENTS.md, hard rules).
@Suite struct LoggingTests {
    @Test func inboxRejectionsLogOnlyTheCaptureIDWhenAvailable() throws {
        let harness = LinkHarness()
        let log = KeptLog()
        let receiver = WatchInboxReceiver(
            locations: harness.locations, layer: PosixFileLayer(), log: KnotLog(.link, sink: log))
        let data = Data("Synthetic payload marker".utf8)
        var (manifest, url) = try harness.convertedRecording(bytes: data)
        let capture = manifest.captureID
        let malformed = Data("Synthetic manifest marker".utf8)
        #expect(receiver.receive(ReceivedFile(url: url, manifest: malformed)) == .rejected)
        #expect(
            receiver.receive(ReceivedFile(url: url, manifest: malformed, metadataCaptureID: capture))
                == .rejected)
        #expect(log.lines("watch_inbox_manifest_decode_failed").map(\.fields) == [[], [.capture(capture)]])

        #expect(receiver.receive(ReceivedFile(url: url, manifest: try manifest.encoded())) == .rejected)
        #expect(log.lines("watch_inbox_invalid_manifest").map(\.fields) == [[.capture(capture)]])

        manifest.payloadSHA256 = sha256(data)
        manifest.payloadByteCount = Int64(data.count) + 1
        #expect(receiver.receive(ReceivedFile(url: url, manifest: try manifest.encoded())) == .rejected)
        #expect(log.lines("watch_inbox_byte_count_mismatch").map(\.fields) == [[.capture(capture)]])
        #expect(log.all.count == 4)
        #expect(log.all.allSatisfy { !$0.line.contains("Synthetic") && !$0.line.contains(url.path) })

        // Missing-receiver diagnostics resolve the capture ID from valid and newer manifests when
        // the envelope metadata omits it.
        let validBytes = try manifest.encoded()
        #expect(PendingLinkMessages.captureID(fromManifest: validBytes, fallback: nil) == capture)
        let newerCapture: CaptureID = harness.ids.make()
        let newerBytes = Data(#"{"format":999,"capture_id":"\#(newerCapture.description)","kind":"voice"}"#.utf8)
        #expect(PendingLinkMessages.captureID(fromManifest: newerBytes, fallback: nil) == newerCapture)
        #expect(PendingLinkMessages.captureID(fromManifest: malformed, fallback: capture) == capture)
        #expect(PendingLinkMessages.captureID(fromManifest: malformed, fallback: nil) == nil)
    }

    @Test func aFailedAdmissionIsLoggedWithItsCaptureID() async throws {
        let harness = LinkHarness()
        let log = KeptLog()
        let link = OutboxLink(
            outbox: harness.outbox, transport: harness.system.launch(.watch), clock: harness.clock,
            log: KnotLog(.link, sink: log))
        try await harness.sendNew(on: link)  // makes Outbox/
        let outbox = harness.locations.outbox.path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outbox)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outbox) }

        let (manifest, url) = try harness.convertedRecording()
        await #expect(throws: KnotError.self) { try await link.send(manifest, file: url) }
        let line = try #require(log.lines("link_admit_failed").first)
        #expect(line.fields.first == .capture(manifest.captureID), "Logged as: \(line.line)")
    }

    @Test func theCoordinatorLogsARecordingItKeepsWithItsCaptureID() async throws {
        let harness = LinkHarness()
        let log = KeptLog()
        let recorder = ScriptedRecorder(locations: harness.locations, layer: PosixFileLayer(), clock: harness.clock)
        let (link, _) = harness.launchWatch()
        let coordinator = WatchCoordinator(
            recorder: recorder, link: link, ids: harness.ids, clock: harness.clock, launchID: harness.ids.make(),
            device: harness.ids.make(), log: KnotLog(.link, sink: log))
        try await harness.sendNew(on: link)  // makes Outbox/
        let outbox = harness.locations.outbox.path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outbox)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outbox) }

        let capture = try await coordinator.start()
        let outcome = await coordinator.stop()
        guard case .kept(capture, _) = outcome else {
            Issue.record("Expected the recording kept, got \(String(describing: outcome)).")
            return
        }
        let mentions = log.all.filter { $0.fields.contains(.capture(capture)) && $0.level == .error }
        #expect(!mentions.isEmpty, "A line names the kept recording: \(log.all.map(\.line))")
    }
}
