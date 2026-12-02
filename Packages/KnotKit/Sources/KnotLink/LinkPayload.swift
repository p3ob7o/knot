import Foundation
import KnotCore

#if canImport(WatchConnectivity)
    import WatchConnectivity
#endif

/// Property-list values exchanged by the session. Decode them on the delegate queue.
enum LinkPayload {
    static func context(_ context: LinkContext) -> [String: Any] {
        var payload: [String: Any] = ["windowSeconds": Int(context.window.length)]
        payload["joinableCaptureEndedAt"] = context.joinableCaptureEndedAt
        if context.heldOpenByCapture { payload["heldOpenByCapture"] = true }
        return payload
    }

    static func context(_ payload: [String: Any]) -> LinkContext? {
        guard let seconds = payload["windowSeconds"] as? Int, seconds % 60 == 0,
            let window = try? AppendWindow(minutes: seconds / 60)
        else { return nil }
        let date = payload["joinableCaptureEndedAt"] as? Date
        if let date, !date.timeIntervalSinceReferenceDate.isFinite { return nil }
        return LinkContext(
            joinableCaptureEndedAt: date, window: window,
            heldOpenByCapture: payload["heldOpenByCapture"] as? Bool ?? false)
    }

    /// NSError also carries failures from outside WatchConnectivity. Treat unfamiliar codes
    /// and domains as a retryable transfer attempt, including an interrupted XPC connection.
    static func failure(domain: String, watchDomain: String, code: Int) -> LinkFailure {
        guard domain == watchDomain else { return .deliveryFailed }
        #if canImport(WatchConnectivity)
            guard let code = WCError.Code(rawValue: code) else { return .deliveryFailed }
            switch code {
            case .sessionNotActivated, .sessionInactive: return .linkNotReady
            case .deviceNotPaired, .watchAppNotInstalled, .companionAppNotInstalled: return .counterpartMissing
            case .insufficientSpace: return .counterpartFull
            case .fileAccessDenied: return .outboxFileMissing
            case .genericError, .sessionNotSupported, .sessionMissingDelegate, .notReachable, .invalidParameter,
                .payloadTooLarge, .payloadUnsupportedTypes, .messageReplyFailed, .messageReplyTimedOut,
                .deliveryFailed, .transferTimedOut, .watchOnlyApp:
                return .deliveryFailed
            @unknown default: return .deliveryFailed
            }
        #else
            switch code {
            case 7004, 7016: return .linkNotReady
            case 7005, 7006, 7018: return .counterpartMissing
            case 7015: return .counterpartFull
            case 7013: return .outboxFileMissing
            default: return .deliveryFailed
            }
        #endif
    }
}
