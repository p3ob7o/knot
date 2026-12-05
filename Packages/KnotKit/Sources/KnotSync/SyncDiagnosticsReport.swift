import Foundation
import KnotCore

/// The sync section of the diagnostics file. It carries no account or record identities.
public struct SyncDiagnosticsReport: Hashable, Sendable, Codable {
    public enum SwitchSetting: String, Hashable, Sendable, Codable {
        case on, off, unset

        init(_ value: Bool?) {
            switch value {
            case true?: self = .on
            case false?: self = .off
            case nil: self = .unset
            }
        }
    }

    public struct Failure: Hashable, Sendable, Codable {
        public let code: String
        public let engineCode: Int?
        public let at: Date

        init(_ error: KnotError, at: Date) {
            code = Self.word(for: error.code)
            engineCode = error.context.engineCode
            self.at = at
        }

        private static let catalogued = Set(KnotError.catalog.map(\.code))

        static func word(for code: ErrorCode) -> String {
            catalogued.contains(code) ? code.rawValue : "unlisted_code"
        }
    }

    public let liveEngine: Bool
    public let gateOpen: Bool
    /// Absent if settings could not be read.
    public let switchSetting: SwitchSetting?
    public let status: String
    public let question: String?
    public let zoneLoss: ZoneLoss?
    public let statusErrorCode: String?
    public let lastFailure: Failure?
    public let pending: Int?
    public let synced: Int?
    public let recordTooLarge: Int?
    public let lastSyncAt: Date?
    public let accountBound: Bool?
}

/// The fixed words in the export and the equivalent static literals for KnotLog, whose
/// fields have no word type. Question codes match the store's sync control row.
struct SyncStatusWords {
    let state: String
    let event: StaticString
    var question: SyncQuestion?
    var error: ErrorCode?

    init(_ status: SyncStatus) {
        switch status {
        case .off:
            (state, event) = ("off", "sync_status state=off")
        case .idle:
            (state, event) = ("idle", "sync_status state=idle")
        case .fetching:
            (state, event) = ("fetching", "sync_status state=fetching")
        case .sending:
            (state, event) = ("sending", "sync_status state=sending")
        case .waiting:
            (state, event) = ("waiting", "sync_status state=waiting")
            error = KnotError.syncTransient.code
        case .paused(let question):
            (state, event) = ("paused", question.diagnosticsWords.event)
            self.question = question
        case .failed(let code):
            (state, event) = ("failed", "sync_status state=failed")
            error = code
        }
    }
}

extension SyncQuestion {
    var diagnosticsWords: (code: String, loss: ZoneLoss?, event: StaticString) {
        switch self {
        case .signedOut:
            ("signed_out", nil, "sync_status state=paused question=signed_out")
        case .accountChanged:
            ("account_changed", nil, "sync_status state=paused question=account_changed")
        case .zoneRemoved(.deleted):
            ("zone_removed", .deleted, "sync_status state=paused question=zone_removed zone_loss=deleted")
        case .zoneRemoved(.purged):
            ("zone_removed", .purged, "sync_status state=paused question=zone_removed zone_loss=purged")
        case .zoneRemoved(.encryptedDataReset):
            (
                "zone_removed", .encryptedDataReset,
                "sync_status state=paused question=zone_removed zone_loss=encrypted_data_reset"
            )
        case .largeDelete:
            ("large_delete", nil, "sync_status state=paused question=large_delete")
        case .restoredStore:
            ("restored_store", nil, "sync_status state=paused question=restored_store")
        case .environmentChanged:
            ("environment_changed", nil, "sync_status state=paused question=environment_changed")
        case .recordTooLarge:
            ("record_too_large", nil, "sync_status state=paused question=record_too_large")
        }
    }
}
