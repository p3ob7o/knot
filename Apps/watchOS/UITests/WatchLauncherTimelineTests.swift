import WidgetKit
import XCTest

final class WatchLauncherTimelineTests: XCTestCase {
    func testExpiredLiveEntryFallsBackToNeutralWhileWidgetKitWithholdsReload() throws {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        let expiry = start.addingTimeInterval(3)
        let live = WatchLauncherEntry(date: start, startedAt: start, expiresAt: expiry)
        let timeline = live.timeline()

        XCTAssertEqual(timeline.policy, .after(expiry))
        XCTAssertEqual(timeline.entries.count, 2)
        XCTAssertEqual(String(localized: timeline.entries[0].title), "Recording")
        XCTAssertEqual(timeline.entries[0].symbol, "mic.fill")
        XCTAssertFalse(timeline.entries[0].showsMark)
        let pastExpiry = expiry.addingTimeInterval(1)
        let fallback = try XCTUnwrap(timeline.entries.last { $0.date <= pastExpiry })
        XCTAssertEqual(fallback.date, expiry)
        XCTAssertNil(fallback.startedAt)
        XCTAssertEqual(String(localized: fallback.title), "Knot")
        XCTAssertFalse(fallback.showsMark)
        XCTAssertNotEqual(fallback.symbol, WatchLauncherEntry(date: pastExpiry).symbol)
    }

    func testIdleAndDeliveryStatesHaveDistinctLabelsAndSymbols() {
        let date = Date(timeIntervalSinceReferenceDate: 1_000)
        let idle = WatchLauncherEntry(date: date)
        XCTAssertEqual(String(localized: idle.title), "Record")
        XCTAssertTrue(idle.showsMark)

        let waiting = WatchLauncherEntry(date: date, waiting: 2)
        XCTAssertEqual(String(localized: waiting.title), "2 waiting")
        XCTAssertEqual(waiting.symbol, "arrow.up.circle")
        XCTAssertFalse(waiting.showsMark)

        let failed = WatchLauncherEntry(date: date, failed: 1)
        XCTAssertEqual(String(localized: failed.title), "1 needs you")
        XCTAssertEqual(failed.symbol, "exclamationmark.triangle.fill")
        XCTAssertFalse(failed.showsMark)

        let multipleFailed = WatchLauncherEntry(date: date, failed: 2)
        XCTAssertEqual(String(localized: multipleFailed.title), "2 need you")
        XCTAssertEqual(multipleFailed.symbol, failed.symbol)
        XCTAssertFalse(multipleFailed.showsMark)

        let mixed = WatchLauncherEntry(date: date, waiting: 2, failed: 1)
        XCTAssertEqual(String(localized: mixed.title), "2 waiting, 1 needs you")
        XCTAssertEqual(mixed.symbol, failed.symbol)
        XCTAssertFalse(mixed.showsMark)

        let mixedMultiple = WatchLauncherEntry(date: date, waiting: 2, failed: 2)
        XCTAssertEqual(String(localized: mixedMultiple.title), "2 waiting, 2 need you")
        XCTAssertEqual(mixedMultiple.symbol, failed.symbol)
        XCTAssertFalse(mixedMultiple.showsMark)
    }
}
