import Foundation
import KnotCore
import Testing

struct MainWindowTitleTests {
    @Test(arguments: [StoreLocations.Flavour.milestone, .dev])
    func usesTheBundleDisplayName(flavour: StoreLocations.Flavour) {
        #expect(
            MainWindowTitle.resolve(infoDictionary: ["CFBundleDisplayName": "Synthetic"], flavour: flavour)
                == "Synthetic")
    }

    @Test
    func trimsTheBundleDisplayName() {
        #expect(
            MainWindowTitle.resolve(infoDictionary: ["CFBundleDisplayName": " \tKnot Dev\n"], flavour: .milestone)
                == "Knot Dev")
    }

    @Test(arguments: [(StoreLocations.Flavour.milestone, "Knot"), (.dev, "Knot Dev")])
    func fallsBackToTheFlavoursName(flavour: StoreLocations.Flavour, expected: String) {
        let unusable: [[String: Any]?] = [
            nil,
            [:],
            ["CFBundleDisplayName": ""],
            ["CFBundleDisplayName": " \t\n"],
            ["CFBundleDisplayName": 7],
        ]
        for infoDictionary in unusable {
            #expect(MainWindowTitle.resolve(infoDictionary: infoDictionary, flavour: flavour) == expected)
        }
    }
}
