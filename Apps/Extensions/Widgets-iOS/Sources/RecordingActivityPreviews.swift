import Foundation
import KnotCore
import KnotIntents
import SwiftUI
import WidgetKit

private enum RecordingPreview {
    static var attributes: KnotRecordingAttributes { KnotRecordingAttributes(captureID: "preview") }
    static let startedAt = Date.now.addingTimeInterval(-12)

    static func state(
        _ phase: RecordingActivityPhase, continuesNote: Bool = false, reason: String? = nil
    ) -> KnotRecordingAttributes.ContentState {
        .init(phase: phase, startedAt: startedAt, continuesNote: continuesNote, failureCode: reason)
    }
}

#Preview("Lock Screen", as: .content, using: RecordingPreview.attributes) {
    RecordingLiveActivity()
} contentStates: {
    RecordingPreview.state(.recording)
    RecordingPreview.state(.recording, continuesNote: true)
    RecordingPreview.state(.saving)
    RecordingPreview.state(.saved)
    RecordingPreview.state(.failed, reason: RecordingEnding.discarded.rawValue)
    RecordingPreview.state(.saved, reason: RecordingEnding.limitReached.rawValue)
    RecordingPreview.state(.saved, reason: RecordingEnding.interrupted.rawValue)
    RecordingPreview.state(.failed, reason: KnotError.microphonePermissionRefused.code.rawValue)
    RecordingPreview.state(.failed, reason: KnotError.writeFailed.code.rawValue)
}

#Preview("Island expanded", as: .dynamicIsland(.expanded), using: RecordingPreview.attributes) {
    RecordingLiveActivity()
} contentStates: {
    RecordingPreview.state(.recording, continuesNote: true)
    RecordingPreview.state(.saved)
    RecordingPreview.state(.failed, reason: KnotError.tooLittleSpace.code.rawValue)
}

#Preview("Island compact", as: .dynamicIsland(.compact), using: RecordingPreview.attributes) {
    RecordingLiveActivity()
} contentStates: {
    RecordingPreview.state(.recording)
    RecordingPreview.state(.saved)
}

#Preview("Island minimal", as: .dynamicIsland(.minimal), using: RecordingPreview.attributes) {
    RecordingLiveActivity()
} contentStates: {
    RecordingPreview.state(.recording)
    RecordingPreview.state(.saved)
}
