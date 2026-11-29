import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@Suite struct CLIStatusAndLookupFakeTests {
    @Test(.tags(.contract), arguments: NoteStoreContract.cliStatusAndLookupChecks)
    func cliStatusAndLookup(_ check: NoteStoreContract.Check) async throws {
        try await check.run(inMemoryStore())
    }

    @Test func configurableStoreMetadata() async throws {
        let clock = FakeClock()
        let ids = SeededIDGenerator(seed: 42, clock: clock)
        let deviceID: DeviceID = ids.make()
        let store = InMemoryNoteStore(clock: clock, ids: ids, deviceID: deviceID)
        let cursor = try await store.cursor()
        let synced = clock.now()
        await store.setMetadata(schemaVersion: 3, lastSyncedAt: synced)
        #expect(
            try await store.storeMetadata()
                == StoreMetadata(
                    schemaVersion: 3, deviceID: deviceID, lastSyncedAt: synced))

        await store.setLastSyncedAt(nil)
        #expect(try await store.storeMetadata() == StoreMetadata(schemaVersion: 3, deviceID: deviceID))
        #expect(try await store.cursor() == cursor)
    }

    @Test func newQueriesDefaultToPortUnavailable() async {
        let store: any NoteStore = UnavailableNoteStore()
        let request = AppendRequest(startedAt: FakeClock().now(), source: .cli)
        await #expect(throws: KnotError.portUnavailable) { try await store.storeMetadata() }
        await #expect(throws: KnotError.portUnavailable) { try await store.findNote(endingWith: "abcd1234") }
        await #expect(throws: KnotError.portUnavailable) { try await store.findSegment(endingWith: "abcd1234") }
        await #expect(throws: KnotError.portUnavailable) {
            try await store.predictPlacementForecast(request, kind: .typed, surface: .commandLine)
        }
    }

    @Test func fakeAppPresenceAnswersItsConfiguredValue() {
        let fake = FakeAppPresence()
        let presence: any AppPresence = fake
        #expect(!presence.isAppRunning)
        fake.setAppRunning(true)
        #expect(presence.isAppRunning)
        fake.setAppRunning(false)
        #expect(!presence.isAppRunning)
    }

    @Test func speechReadinessUpdatesIndependentlyOfStoreMetadata() async throws {
        let clock = FakeClock()
        let ids = SeededIDGenerator(seed: 42, clock: clock)
        let store = InMemoryNoteStore(clock: clock, ids: ids, deviceID: ids.make())
        let metadata = try await store.storeMetadata()
        let fake = FakeSpeechReadinessProbe(.installing)
        let probe: any SpeechReadinessProbe = fake

        #expect(await probe.readiness() == .installing)
        fake.setReadiness(.ready)
        #expect(await probe.readiness() == .ready)
        #expect(try await store.storeMetadata() == metadata)
    }

    @Test func unavailableProbesAnswerTheirDefaults() async {
        #expect(!UnavailableAppPresence().isAppRunning)
        #expect(await UnavailableSpeechReadinessProbe().readiness() == .unavailable)
    }
}
