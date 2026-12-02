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
        let pastExpiry = expiry.addingTimeInterval(1)
        let fallback = try XCTUnwrap(timeline.entries.last { $0.date <= pastExpiry })
        XCTAssertEqual(fallback.date, expiry)
        XCTAssertNil(fallback.startedAt)
        XCTAssertEqual(String(localized: fallback.title), "Knot")
        XCTAssertNotEqual(fallback.symbol, WatchLauncherEntry(date: pastExpiry).symbol)
    }
}
