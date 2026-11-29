import CloudKit
import Foundation
import KnotCore

enum CloudFailure {
    static func translate(_ error: any Error, now: Date = Date()) -> KnotError {
        if let error = error as? KnotError { return error }
        if error is CancellationError { return .cancelled }
        guard let error = error as? CKError else { return .syncFinal }
        let condition: KnotError
        switch error.code {
        case .operationCancelled: condition = .cancelled
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
            .zoneBusy, .notAuthenticated, .accountTemporarilyUnavailable:
            condition = .syncTransient
        case .zoneNotFound, .userDeletedZone: condition = .syncZoneMissing
        case .serverRecordChanged: condition = .syncServerRecordChanged
        case .unknownItem, .changeTokenExpired: condition = .syncUnknownItem
        case .quotaExceeded: condition = .syncQuotaExceeded
        case .limitExceeded: condition = .syncLimitExceeded
        default: condition = .syncFinal
        }
        let retry = error.retryAfterSeconds ?? (error.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue
        let retryAt = retry.flatMap { $0.isFinite && $0 >= 0 ? now.addingTimeInterval($0) : nil }
        return condition.with(.init(retryAt: retryAt, engineCode: error.code.rawValue))
    }

    static func zoneLoss(_ error: CKError) -> ZoneLoss {
        if (error.userInfo[CKErrorUserDidResetEncryptedDataKey] as? Bool) == true { return .encryptedDataReset }
        return error.code == .userDeletedZone ? .purged : .deleted
    }
}
