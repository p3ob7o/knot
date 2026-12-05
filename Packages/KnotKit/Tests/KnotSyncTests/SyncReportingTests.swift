import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Synchronization
import Testing

@testable import KnotSync

@Suite struct SyncReportingTests {
    private final class Sink: LogSink {
        private let storage = Mutex<[LogRecord]>([])
        var records: [LogRecord] { storage.withLock { $0 } }
        let events = AsyncStream.makeStream(of: LogRecord.self)
        func write(_ record: LogRecord) {
            storage.withLock { $0.append(record) }
            events.continuation.yield(record)
        }
    }

    @Test func engineLogsTransitionsAndTransferCounts() async throws {
        let simulation = try ReplicaSimulation()
        defer { simulation.close() }
        let replica = try simulation.replica(1)
        let sink = Sink()
        let engine = SyncCore(
            repository: replica.store.sync, transport: replica.transport, clock: replica.clock,
            updates: SyncStatusUpdates(log: KnotLog(.sync, sink: sink)))
        let receipt = try await replica.capture("Synthetic sync canary")
        let segment = try #require(receipt.segmentIDs.first)
        await engine.start()
        try await engine.syncNow()

        await simulation.cloud.purge(
            [WireAddress(.segment, segment.description)], in: ReplicaSimulation.development, keepHistory: true)
        try await engine.syncNow()

        await replica.transport.failNextFetch(.syncTransient)
        await #expect(throws: KnotError.syncTransient) { try await engine.syncNow() }

        _ = try await replica.capture("Another synthetic sync canary")
        await replica.transport.respondToNextSend(with: [.rejected(.syncQuotaExceeded), .rejected(.syncQuotaExceeded)])
        await #expect(throws: KnotError.syncQuotaExceeded) { try await engine.syncNow() }

        let generation = try #require(await engine.generation)
        try await engine.pause(.restoredStore, generation: generation)
        try await engine.pause(.restoredStore, generation: generation)
        await engine.stop()

        let records = sink.records
        #expect(records.first?.line == "sync_run_started")
        #expect(records.last?.line == "sync_run_stopped")
        #expect(
            records.map(\.event).filter { $0.hasPrefix("sync_status") } == [
                "sync_status state=idle",
                "sync_status state=fetching",
                "sync_status state=sending",
                "sync_status state=idle",
                "sync_status state=fetching",
                "sync_status state=sending",
                "sync_status state=idle",
                "sync_status state=fetching",
                "sync_status state=waiting",
                "sync_status state=fetching",
                "sync_status state=sending",
                "sync_status state=failed",
                "sync_status state=paused question=restored_store",
                "sync_status state=off",
            ])
        #expect(records.map(\.line).contains("sync_fetch_completed records_received=1 deletions_received=0"))
        #expect(
            records.contains {
                $0.event == "sync_fetch_completed" && $0.fields.contains(.number("deletions_received", 1))
            })
        #expect(records.map(\.line).contains("sync_send_completed records_sent=2 records_rejected=0"))
        #expect(records.map(\.line).contains("sync_send_completed records_sent=0 records_rejected=2"))
        #expect(records.allSatisfy { $0.category == .sync && $0.level == .notice })
        for record in records {
            for field in record.fields {
                switch field {
                case .number, .flag, .code: break
                default: Issue.record("Unexpected field type in \(record.event)")
                }
            }
        }
        let lines = records.map(\.line).joined(separator: "\n")
        #expect(!lines.contains("canary"))
        #expect(!lines.contains(ReplicaSimulation.development.account))
        #expect(!lines.contains(segment.description))
    }

    @Test func failedStartRetainsOnlySafeFields() async throws {
        let sink = Sink()
        let clock = FakeClock(SimulatedCloud.epoch)
        let signed = try #require(
            SignedCloudConfiguration(
                identifier: "iCloud.synthetic.knot",
                entitlements: [
                    "com.apple.developer.icloud-container-identifiers": ["iCloud.synthetic.knot"],
                    "com.apple.developer.icloud-services": ["CloudKit"],
                    "com.apple.developer.icloud-container-environment": "Development",
                ]))
        let ports = AppEnvironment.unavailable
        let ids = SeededIDGenerator(seed: 29, clock: clock)
        let engine = LiveSyncEngine(
            signed: signed,
            store: { () throws(KnotError) in
                throw KnotError.storeNotOpen.with(.init(noteID: ids.make(), engineCode: 7))
            },
            local: ports.fetcher, files: ports.assets, settings: ports.settings, notes: ports.notes, clock: clock,
            log: KnotLog(.sync, sink: sink))
        await engine.start()
        await engine.start()
        let records = sink.records
        #expect(
            records.map(\.line) == [
                "sync_run_failed code=store_not_open engine_code=7",
                "sync_status state=failed last_success_known=false code=store_not_open",
                "sync_run_failed code=store_not_open engine_code=7",
            ])
        #expect(records.map(\.level) == [.error, .notice, .error])
        #expect(records.first?.fields == [.code(KnotError.storeNotOpen.code), .number("engine_code", 7)])
        let report = await KnotSyncLive.diagnostics(engine, gateOpen: true, settings: ports.settings, repository: nil)
        #expect(report.liveEngine)
        #expect(report.status == "failed")
        #expect(report.lastFailure?.code == "store_not_open")
        #expect(report.lastFailure?.engineCode == 7)
        #expect(report.lastFailure?.at == clock.now())
    }

    @Test func monitorAndForegroundLogTheirWakeSources() async throws {
        let sink = Sink()
        let clock = FakeClock(SimulatedCloud.epoch)
        let ids = SeededIDGenerator(seed: 29, clock: clock)
        let notes = InMemoryNoteStore(clock: clock, ids: ids, deviceID: ids.make())
        let settings = InMemorySettingsStore()
        let ports = AppEnvironment.unavailable
        let signed = try #require(
            SignedCloudConfiguration(
                identifier: "iCloud.synthetic.knot",
                entitlements: [
                    "com.apple.developer.icloud-container-identifiers": ["iCloud.synthetic.knot"],
                    "com.apple.developer.icloud-services": ["CloudKit"],
                    "com.apple.developer.icloud-container-environment": "Development",
                ]))
        let engine = LiveSyncEngine(
            signed: signed, store: { () throws(KnotError) in throw .storeNotOpen },
            local: ports.fetcher, files: ports.assets, settings: settings, notes: notes, clock: clock,
            log: KnotLog(.sync, sink: sink))
        await engine.monitor()
        var changed = Settings.defaults
        changed.cleanupEnabled.toggle()
        try await settings.save(changed)
        let now = clock.now()
        _ = try await notes.record(
            NewCapture(
                id: ids.make(), kind: .typed, origin: CaptureOrigin(source: .cli, surface: .app), launchID: ids.make(),
                placement: .newNote,
                startedAt: now, endedAt: now, body: .text("Synthetic wake capture"), revision: 1))
        let cursor = try await notes.cursor()
        await KnotSyncLive.appCameForward(engine)
        let expected: Set<String> = [
            "sync_wake cause=store_change pass_running=false store_counter=\(cursor.counter)",
            "sync_wake cause=settings_change pass_running=false",
            "sync_wake cause=app_foreground pass_running=false",
        ]
        let observed = await SuiteWait.value("the store, settings and foreground wakes") {
            var remaining = expected
            for await record in sink.events.stream {
                remaining.remove(record.line)
                if remaining.isEmpty { return true }
            }
            return false
        }
        await engine.close()
        #expect(observed == true)
        #expect(sink.records.allSatisfy { $0.category == .sync && $0.level == .notice })
    }

    @Test func scheduledTransportWakesHaveDistinctCausesWhilePassIsRunning() async throws {
        let sink = Sink()
        let log = KnotLog(.sync, sink: sink)
        let coordinator = EngineCoordinator(
            epoch: UUID(), expectedAccount: "synthetic-account", pendingCount: { 0 },
            wake: { $0.log(to: log, passRunning: true) }, accountChanged: { _, _ in })
        await coordinator.beganFetch(scheduled: true)
        await coordinator.reportedZoneLoss(.purged, zone: WireZone.stream.cloudID)
        let record = try WireRecord.identity(UUID()).cloudRecord()
        await coordinator.receivedRecords([(record, SimulatedCloud.epoch)], deleted: [])
        await coordinator.finishedFetch(scheduled: true, streamHasChanges: false)
        #expect(
            sink.records.map(\.line) == [
                "sync_wake cause=scheduled_zone_loss pass_running=true",
                "sync_wake cause=records_without_receiver pass_running=true",
                "sync_wake cause=scheduled_fetch_replay pass_running=true",
            ])
    }

    @Test func retryFailureLogsTheScheduledDelay() {
        let sink = Sink()
        let updates = SyncStatusUpdates(log: KnotLog(.sync, sink: sink))
        updates.recordFailure(.syncTransient.with(.init(engineCode: 3)), at: SimulatedCloud.epoch, retryDelay: 12.5)
        #expect(sink.records.map(\.line) == ["sync_run_failed code=sync_transient engine_code=3 retry_delay_ms=12500"])
        #expect(sink.records.map(\.level) == [.error])
        #expect(
            sink.records.first?.fields == [
                .code(KnotError.syncTransient.code), .number("engine_code", 3),
                .number("retry_delay_ms", 12500),
            ])
        #expect(updates.snapshot.1?.code == "sync_transient")
    }
}
