import SwiftUI
import WidgetKit

/// The iPhone and iPad extension renders controls and Live Activities.
/// The actions run in the app process (docs/architecture.md §14).
@main
struct KnotWidgets: WidgetBundle {
    var body: some Widget {
        RecordControl()
        NewNoteControl()
        SearchControl()
        RecordingLiveActivity()
    }
}
