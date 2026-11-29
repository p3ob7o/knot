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
        await store.setMetadata(schemaVersion: 3, lastSyncedAt: synced, speechReadiness: .ready)
        #expect(
            try await store.storeMetadata()
                == StoreMetadata(
                    schemaVersion: 3, deviceID: deviceID, lastSyncedAt: synced, speechReadiness: .ready))

        await store.setLastSyncedAt(nil)
        await store.setSpeechReadiness(.installing)
        #expect(
            try await store.storeMetadata()
                == StoreMetadata(
                    schemaVersion: 3, deviceID: deviceID, speechReadiness: .installing))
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
        var presence = FakeAppPresence()
        #expect(!presence.isAppRunning)
        presence.isAppRunning = true
        #expect(presence.isAppRunning)
    }
}
