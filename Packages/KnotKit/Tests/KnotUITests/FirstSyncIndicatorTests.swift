import Foundation
import KnotCore
import KnotUI
import Testing

private enum FirstSyncScenario: String, CaseIterable {
    case firstFetchSucceeds
    case syncedBeforeLaunch
    case firstFetchFails
    case firstFetchWaits
    case firstFetchPauses
    case syncIsSwitchedOffAndOn

    var steps: [(status: SyncStatus, showsIndicator: Bool)] {
        let success = SyncStatus.idle(lastSuccess: Date(timeIntervalSince1970: 1))
        switch self {
        case .firstFetchSucceeds:
            return [
                (.off, false), (.idle(lastSuccess: nil), false), (.fetching, true), (.fetching, true),
                (.sending(remaining: 1), false), (success, false), (.fetching, false),
            ]
        case .syncedBeforeLaunch:
            return [(success, false), (.fetching, false)]
        case .firstFetchFails:
            return [(.fetching, true), (.failed(KnotError.syncFinal.code), false), (.fetching, false)]
        case .firstFetchWaits:
            return [(.fetching, true), (.waiting(until: nil), false), (.fetching, false)]
        case .firstFetchPauses:
            return [(.fetching, true), (.paused(.signedOut), false), (.fetching, false)]
        case .syncIsSwitchedOffAndOn:
            return [(.fetching, true), (.off, false), (.idle(lastSuccess: nil), false), (.fetching, false)]
        }
    }
}

@Test(arguments: FirstSyncScenario.allCases, [false, true])
private func firstSyncIndicator(_ scenario: FirstSyncScenario, hasRows: Bool) {
    var indicator = FirstSyncIndicator()
    for (index, step) in scenario.steps.enumerated() {
        indicator.update(step.status)
        #expect(
            indicator.isVisible(hasRows: hasRows) == (step.showsIndicator && !hasRows),
            "\(scenario.rawValue), step \(index + 1)")
    }
}
