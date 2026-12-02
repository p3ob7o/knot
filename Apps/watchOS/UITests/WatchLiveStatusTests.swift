#if DEBUG
    import KnotCore
    import KnotLink
    import KnotUI
    import Synchronization
    import XCTest

    final class WatchLiveStatusTests: XCTestCase {
        @MainActor
        func testLatePhoneContextUsesTheOriginalLiveStart() async throws {
            let context = Mutex<LinkContext?>(nil)
            let startRead = Mutex<Date?>(nil)
            var composition = WatchComposition.make(.preview(WatchPreview(pressGap: 2)))
            composition.forecast = { start in
                startRead.withLock { $0 = start }
                return context.withLock { $0?.continuesNote(at: start) == true }
            }
            let tick = ControlledTick()
            let model = RecordScreenModel(
                composition: composition, announcer: RecordingAnnouncer(), liveStatusTick: tick.wait)
            defer { tick.finish() }
            guard case .started(let capture) = try await model.startRecording() else {
                return XCTFail("Expected a live recording.")
            }
            let start = try XCTUnwrap(capture.liveSince)
            try await expect(tick.firstWait)
            XCTAssertFalse(model.continuesNote)

            let lateContext = LinkContext(joinableCaptureEndedAt: start.addingTimeInterval(-299), window: .default)
            XCTAssertFalse(lateContext.continuesNote(at: start.addingTimeInterval(2)))
            context.withLock { $0 = lateContext }
            tick.advance()
            try await expect(tick.secondWait)

            XCTAssertEqual(startRead.withLock { $0 }, start)
            XCTAssertTrue(model.continuesNote)
            _ = try await model.stopRecording()
            try await expect(tick.cancelledWait)
        }

        @MainActor
        func testCrossingTheLowStorageThresholdWhileLiveUpdatesTheWarning() async throws {
            let space = Mutex<Int64>(181 << 20)
            var composition = WatchComposition.make(.preview(WatchPreview(pressGap: 2)))
            composition.freeBytes = { space.withLock { $0 } }
            let tick = ControlledTick()
            let model = RecordScreenModel(
                composition: composition, announcer: RecordingAnnouncer(), liveStatusTick: tick.wait)
            defer { tick.finish() }
            guard case .started = try await model.startRecording() else {
                return XCTFail("Expected a live recording.")
            }
            try await expect(tick.firstWait)
            XCTAssertFalse(model.lowSpace)

            space.withLock { $0 = 179 << 20 }
            tick.advance()
            try await expect(tick.secondWait)

            XCTAssertTrue(model.lowSpace)
            XCTAssertTrue(model.phase.isRecording)
            _ = try await model.stopRecording()
            try await expect(tick.cancelledWait)
        }

        @MainActor
        private func expect(_ expectation: XCTestExpectation) async throws {
            let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
            guard result == .completed else {
                throw TickFailure(description: expectation.description)
            }
        }
    }

    private struct TickFailure: Error {
        let description: String
    }

    @MainActor
    private final class ControlledTick {
        let firstWait = XCTestExpectation(description: "First refresh completed")
        let secondWait = XCTestExpectation(description: "Second refresh completed")
        let cancelledWait = XCTestExpectation(description: "Stopping cancelled the pending tick")
        private let permits = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private var waits = 0

        func wait() async throws {
            waits += 1
            if waits == 1 { firstWait.fulfill() }
            if waits == 2 { secondWait.fulfill() }
            var iterator = permits.stream.makeAsyncIterator()
            guard await iterator.next() != nil else {
                if Task.isCancelled { cancelledWait.fulfill() }
                throw CancellationError()
            }
            try Task.checkCancellation()
        }

        func advance() { permits.continuation.yield(()) }

        func finish() { permits.continuation.finish() }
    }
#endif
