#if os(iOS)
    import ActivityKit
    import Foundation
    import KnotCore

    public struct KnotRecordingAttributes: ActivityAttributes {
        public struct ContentState: Codable, Hashable, Sendable {
            public var phase: RecordingActivityPhase
            public var startedAt: Date
            public var continuesNote: Bool
            /// A reason code from the error catalog.
            public var failureCode: String?

            public init(
                phase: RecordingActivityPhase, startedAt: Date, continuesNote: Bool, failureCode: String? = nil
            ) {
                self.phase = phase
                self.startedAt = startedAt
                self.continuesNote = continuesNote
                self.failureCode = failureCode
            }
        }

        public let captureID: String

        public init(captureID: String) {
            self.captureID = captureID
        }
    }
#endif
