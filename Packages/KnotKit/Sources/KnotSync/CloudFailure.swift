import CloudKit
import Foundation
import KnotCore

enum CloudFailure {
    static func translate(_ error: any Error, now: Date = Date()) -> KnotError {
        if let error = error as? KnotError { return error }
        if error is CancellationError { return .cancelled }
        guard let error = error as? CKError else { return .syncFinal }
        if error.code == .partialFailure, let items = error.partialErrorsByItemID {
            let causes = items.values.filter { ($0 as? CKError)?.code != .batchRequestFailed }
            let failures = (causes.isEmpty ? Array(items.values) : causes).map { translate($0, now: now) }
            let priority: [KnotError] = [
                .syncZoneMissing, .syncQuotaExceeded, .cancelled, .syncTransient,
                .syncServerRecordChanged, .syncUnknownItem, .syncLimitExceeded, .syncFinal,
            ]
            for condition in priority {
                if let failure = failures.filter({ $0.code == condition.code }).max(by: {
                    ($0.context.retryAt ?? .distantPast) < ($1.context.retryAt ?? .distantPast)
                }) {
                    return failure
                }
            }
        }
        let condition: KnotError
        switch error.code {
        case .operationCancelled: condition = .cancelled
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
            .zoneBusy, .serverResponseLost, .notAuthenticated, .accountTemporarilyUnavailable:
            condition = .syncTransient
        case .zoneNotFound, .userDeletedZone: condition = .syncZoneMissing
        case .serverRecordChanged: condition = .syncServerRecordChanged
        case .unknownItem, .assetNotAvailable, .changeTokenExpired: condition = .syncUnknownItem
        case .quotaExceeded: condition = .syncQuotaExceeded
        case .limitExceeded: condition = .syncLimitExceeded
        default: condition = .syncFinal
        }
        let retry = error.retryAfterSeconds ?? (error.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
        let retryAt = retry.flatMap { $0.isFinite && $0 >= 0 ? now.addingTimeInterval($0) : nil }
        return condition.with(.init(retryAt: retryAt, engineCode: error.code.rawValue))
    }

    static func zoneLoss(_ error: CKError) -> ZoneLoss {
        if error.code == .partialFailure, let items = error.partialErrorsByItemID {
            let losses = items.values.compactMap { $0 as? CKError }.map(zoneLoss)
            if losses.contains(.encryptedDataReset) { return .encryptedDataReset }
            if losses.contains(.purged) { return .purged }
        }
        if (error.userInfo[CKErrorUserDidResetEncryptedDataKey] as? Bool) == true { return .encryptedDataReset }
        return error.code == .userDeletedZone ? .purged : .deleted
    }
}
