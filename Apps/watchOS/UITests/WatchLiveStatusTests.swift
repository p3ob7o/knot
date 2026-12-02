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
            let model = RecordScreenModel(composition: composition, announcer: RecordingAnnouncer())
            guard case .started(let capture) = try await model.startRecording() else {
                return XCTFail("Expected a live recording.")
            }
            let start = try XCTUnwrap(capture.liveSince)
            XCTAssertFalse(model.continuesNote)

            let lateContext = LinkContext(joinableCaptureEndedAt: start.addingTimeInterval(-299), window: .default)
            XCTAssertFalse(lateContext.continuesNote(at: start.addingTimeInterval(2)))
            context.withLock { $0 = lateContext }
            let refreshed = await model.refreshLiveStatus(for: capture.captureID)

            XCTAssertTrue(refreshed)
            XCTAssertEqual(startRead.withLock { $0 }, start)
            XCTAssertTrue(model.continuesNote)
            _ = try await model.stopRecording()
            let refreshedAfterStop = await model.refreshLiveStatus(for: capture.captureID)
            XCTAssertFalse(refreshedAfterStop)
        }

        @MainActor
        func testCrossingTheLowStorageThresholdWhileLiveUpdatesTheWarning() async throws {
            let space = Mutex<Int64>(181 << 20)
            var composition = WatchComposition.make(.preview(WatchPreview(pressGap: 2)))
            composition.freeBytes = { space.withLock { $0 } }
            let model = RecordScreenModel(composition: composition, announcer: RecordingAnnouncer())
            guard case .started(let capture) = try await model.startRecording() else {
                return XCTFail("Expected a live recording.")
            }
            XCTAssertFalse(model.lowSpace)

            space.withLock { $0 = 179 << 20 }
            let refreshed = await model.refreshLiveStatus(for: capture.captureID)

            XCTAssertTrue(refreshed)
            XCTAssertTrue(model.lowSpace)
            XCTAssertTrue(model.phase.isRecording)
            _ = try await model.stopRecording()
        }
    }
#endif
