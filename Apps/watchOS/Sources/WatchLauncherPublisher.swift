import Foundation
import KnotCore
import WidgetKit

/// Counts move on outbox acknowledgements, including when the capture screen has no new outcome.
@MainActor
final class WatchLauncherPublisher {
    private let defaults: UserDefaults

    init?(suite: String) {
        guard let defaults = UserDefaults(suiteName: suite) else { return nil }
        self.defaults = defaults
    }

    func publish(_ counts: WatchLinkCounts) {
        let key = WatchLauncherDefaults.countsKey
        let value = [counts.waiting, counts.failed]
        guard defaults.array(forKey: key) as? [Int] != value else { return }
        defaults.set(value, forKey: key)
        Self.reload()
    }

    static func reload() {
        WidgetCenter.shared.reloadAllTimelines()
        ControlCenter.shared.reloadAllControls()
    }
}
