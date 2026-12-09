import Foundation
import KnotCore

/// The app's display name, which titles the main window and names the app in the menu bar, so
/// that `Knot` and `Knot Dev` can be told apart when both run.
enum MainWindowTitle {
    static func resolve(infoDictionary: [String: Any]?, flavour: StoreLocations.Flavour) -> String {
        if let displayName = (infoDictionary?["CFBundleDisplayName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !displayName.isEmpty
        {
            return displayName
        }
        return flavour == .milestone ? "Knot" : "Knot Dev"
    }
}
