import Foundation
import KnotCore
import Synchronization

/// Takes ownership of a delivered file while the session's temporary URL still exists.
final class WatchInboxReceiver: Sendable {
    enum Receipt: Equatable, Sendable {
        case verified(CaptureID)
        case kept(CaptureID)
        case rejected
    }

    private let locations: StoreLocations
    private let layer: any FileLayer
    private let files: DurableFile
    private let mismatches = Mutex<[CaptureID: Int]>([:])
    private let log = KnotLog(.link)

    init(locations: StoreLocations, layer: any FileLayer) {
        self.locations = locations
        self.layer = layer
        files = DurableFile(layer: layer, root: locations.sharedRoot)
    }

    func receive(_ file: ReceivedFile) -> Receipt {
        let manifest: CaptureManifest
        do {
            manifest = try CaptureManifest.decode(file.manifest)
        } catch {
            if error.code == KnotError.inboxItemNewerVersion.code, let capture = error.context.captureID {
                return preserve(file, capture: capture, verified: false)
            }
            return .rejected
        }
        let capture = manifest.captureID
        guard manifest.kind == .voice, manifest.origin.surface == .watch, manifest.endedAt != nil,
            let expected = manifest.payloadSHA256
        else { return .rejected }
        do {
            let digest = try WatchOutbox.digest(of: file.url, capture: capture)
            if digest.sha256 == expected {
                guard manifest.payloadByteCount == nil || manifest.payloadByteCount == digest.byteCount
                else { return .rejected }
                let receipt = preserve(file, capture: capture, verified: true)
                if case .verified = receipt { mismatches.withLock { $0[capture] = nil } }
                return receipt
            }
            let count = mismatches.withLock { counts in
                let count = min((counts[capture] ?? 0) + 1, 3)
                counts[capture] = count
                return count
            }
            log.capture(capture, "watch_inbox_checksum_mismatch", .number("count", count))
            return count == 3 ? preserve(file, capture: capture, verified: false) : .rejected
        } catch {
            log.failure(error.about(capture: capture), "watch_inbox_read_failed")
            return .rejected
        }
    }

    private func preserve(_ file: ReceivedFile, capture: CaptureID, verified: Bool) -> Receipt {
        let payload = locations.inboxPayload(capture, kind: .voice)
        let manifest = locations.inboxManifest(capture)
        do {
            // Keep the first damaged copy, and never replace good bytes with a damaged retry.
            if !verified, layer.entryKind(payload) != nil, layer.entryKind(manifest) != nil { return .rejected }
            try files.move(file.url, to: payload)
            try files.place(file.manifest, at: manifest)
            return verified ? .verified(capture) : .kept(capture)
        } catch {
            log.failure(error.about(capture: capture), "watch_inbox_place_failed")
            return .rejected
        }
    }
}
