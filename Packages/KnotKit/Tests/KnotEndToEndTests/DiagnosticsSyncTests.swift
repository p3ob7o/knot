import Foundation
import KnotCore
import KnotSync
import KnotTestSupport
import Testing

@testable import KnotApp
@testable import KnotStore

@Suite("The diagnostics export's sync section")
struct DiagnosticsSyncTests {
    private struct Engine: SyncEngine {
        let status: SyncStatus

        func statusUpdates() -> AsyncStream<SyncStatus> {
            AsyncStream { continuation in
                continuation.yield(status)
                continuation.finish()
            }
        }

        func start() async {}
        func stop() async {}
        func syncNow() async throws(KnotError) {}
        func answer(_ question: SyncQuestion, _ answer: SyncAnswer) async {}
    }

    @Test func noLiveEngineAndOlderFiles() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let composition = folder.compose(level: .m2)
        _ = try #require(await launch(composition))
        let data = await composition.diagnostics.exportData()
        let file = try JSONDecoder.iso8601.decode(DiagnosticsFile.self, from: data)
        let sync = try #require(file.sync)
        #expect(!sync.liveEngine)
        #expect(!sync.gateOpen)
        #expect(sync.switchSetting == .unset)
        #expect(sync.status == "off")
        #expect(sync.lastFailure == nil)
        #expect(sync.pending == 0)
        #expect(sync.synced == 0)
        #expect(sync.recordTooLarge == 0)
        #expect(sync.lastSyncAt == nil)
        #expect(sync.accountBound == false)

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "sync")
        let older = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder.iso8601.decode(DiagnosticsFile.self, from: older).sync == nil)
    }

    @Test func diagnosticsAreAvailableBeforeTheStoreOpens() async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let composition = folder.compose()
        let file = await composition.diagnostics.export()
        let sync = try #require(file.sync)
        #expect(!file.store.open)
        #expect(sync.status == "off")
        #expect(sync.gateOpen)
        #expect(sync.switchSetting == nil)
        #expect(sync.pending == nil)
        #expect(sync.accountBound == nil)
    }

    @Test(arguments: [
        (SyncStatus.off, "off", nil as String?, nil as ZoneLoss?, nil as String?),
        (.idle(lastSuccess: nil), "idle", nil, nil, nil),
        (.fetching, "fetching", nil, nil, nil),
        (.sending(remaining: 2), "sending", nil, nil, nil),
        (.waiting(until: nil), "waiting", nil, nil, "sync_transient"),
        (.failed(KnotError.syncQuotaExceeded.code), "failed", nil, nil, "sync_quota_exceeded"),
        (.failed("synthetic-secret"), "failed", nil, nil, "unlisted_code"),
        (.paused(.signedOut), "paused", "signed_out", nil, nil),
        (.paused(.accountChanged), "paused", "account_changed", nil, nil),
        (.paused(.zoneRemoved(.deleted)), "paused", "zone_removed", .deleted, nil),
        (.paused(.zoneRemoved(.purged)), "paused", "zone_removed", .purged, nil),
        (.paused(.zoneRemoved(.encryptedDataReset)), "paused", "zone_removed", .encryptedDataReset, nil),
        (.paused(.largeDelete(notes: 5, ofTotal: 7)), "paused", "large_delete", nil, nil),
        (.paused(.restoredStore), "paused", "restored_store", nil, nil),
        (.paused(.environmentChanged), "paused", "environment_changed", nil, nil),
        (.paused(.recordTooLarge(count: 2)), "paused", "record_too_large", nil, nil),
    ])
    func fakeEngineStatuses(row: (SyncStatus, String, String?, ZoneLoss?, String?)) async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let composition = folder.compose()
        let exporter = DiagnosticsExporter(composition: composition, sync: Engine(status: row.0))
        let data = await exporter.exportData()
        let status = try #require(try JSONDecoder.iso8601.decode(DiagnosticsFile.self, from: data).sync)
        #expect(status.status == row.1)
        #expect(status.question == row.2)
        #expect(status.zoneLoss == row.3)
        #expect(status.statusErrorCode == row.4)
        #expect(!String(decoding: data, as: UTF8.self).contains("synthetic-secret"))
    }

    @Test(arguments: [false, true])
    func retainedBindingAndPersistedQuestion(enabled: Bool) async throws {
        let folder = LiveFolder()
        defer { folder.remove() }
        let composition = folder.compose()
        _ = try #require(await launch(composition))
        let ports = try composition.gate.ports()
        var settings = try await ports.settings.load()
        settings.syncEnabled = enabled
        try await ports.settings.save(settings)
        let capture = try await typeLine("Synthetic diagnostic note", in: composition)
        _ = try await composition.environment.engine.end(capture.captureID)

        let repository = ports.opened.sync
        let run = try await repository.beginRun()
        let account = "synthetic-account-canary"
        let zone = UUID()
        let bound = try await repository.transitionAccount(account, environment: .development, generation: run)
        let generation = try await repository.observeZone(zone, generation: bound)
        let fetch = try await repository.beginFetch(fullInventory: false, generation: generation)
        _ = try await repository.settleFetch(fetch, everyZoneSucceeded: true, generation: generation)
        try await repository.setQuestion(.zoneRemoved(.purged), generation: generation)

        let data = await composition.diagnostics.exportData()
        let sync = try #require(try JSONDecoder.iso8601.decode(DiagnosticsFile.self, from: data).sync)
        #expect(sync.switchSetting == (enabled ? .on : .off))
        #expect(sync.status == "off")
        #expect(sync.question == "zone_removed")
        #expect(sync.zoneLoss == .purged)
        #expect(sync.accountBound == true)
        #expect((sync.pending ?? 0) > 0)
        #expect(sync.pending == (try await repository.diagnostics().pending))
        #expect(sync.lastSyncAt != nil)
        let json = String(decoding: data, as: UTF8.self).lowercased()
        #expect(!json.contains(account))
        #expect(!json.contains(zone.uuidString.lowercased()))
    }
}
