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
    private let receiptLock = Mutex(())
    private let log = KnotLog(.link)

    init(locations: StoreLocations, layer: any FileLayer) {
        self.locations = locations
        self.layer = layer
        files = DurableFile(layer: layer, root: locations.sharedRoot)
    }

    func receive(_ file: ReceivedFile) -> Receipt {
        receiptLock.withLock { _ in receiveSerially(file) }
    }

    private func receiveSerially(_ file: ReceivedFile) -> Receipt {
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
        let counter = locations.sharedRoot.appending(path: "WatchMismatchCounts", directoryHint: .isDirectory)
            .appending(path: capture.description, directoryHint: .notDirectory)
        do throws(KnotError) {
            let digest = try WatchOutbox.digest(of: file.url, capture: capture)
            if digest.sha256 == expected {
                guard manifest.payloadByteCount == nil || manifest.payloadByteCount == digest.byteCount
                else { return .rejected }
                let receipt = preserve(file, capture: capture, verified: true)
                if case .verified = receipt { clearCounter(counter, capture: capture) }
                return receipt
            }
            if layer.entryKind(locations.inboxPayload(capture, kind: .voice)) != nil,
                layer.entryKind(locations.inboxManifest(capture)) != nil
            {
                clearCounter(counter, capture: capture)
                return .rejected
            }
            let previous: UInt8
            if layer.entryKind(counter) == nil {
                previous = 0
            } else {
                let bytes = try layer.read(counter)
                guard bytes.count == 1, let value = bytes.first, value <= 3 else {
                    throw KnotError.inboxItemUnreadable
                }
                previous = value
            }
            let count = min(previous + 1, 3)
            try files.place(Data([count]), at: counter)
            log.capture(capture, "watch_inbox_checksum_mismatch", .number("count", Int(count)))
            guard count == 3 else { return .rejected }
            let receipt = preserve(file, capture: capture, verified: false)
            if case .kept = receipt { clearCounter(counter, capture: capture) }
            return receipt
        } catch {
            log.failure(error.about(capture: capture), "watch_inbox_read_failed")
            return .rejected
        }
    }

    private func clearCounter(_ url: URL, capture: CaptureID) {
        do {
            try files.remove(url)
        } catch {
            log.failure(error.about(capture: capture), "watch_inbox_counter_remove_failed")
        }
    }

    private func preserve(_ file: ReceivedFile, capture: CaptureID, verified: Bool) -> Receipt {
        let payload = locations.inboxPayload(capture, kind: .voice)
        let manifest = locations.inboxManifest(capture)
        do throws(any Error) {
            // Keep the first damaged copy, and never replace good bytes with a damaged retry.
            if !verified, layer.entryKind(payload) != nil, layer.entryKind(manifest) != nil { return .rejected }
            #if os(iOS)
                // A rename keeps the source's protection class. Set Class C before the
                // atomic move publishes the file for ingest, and let the move sync it.
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: file.url.path)
            #endif
            try files.move(file.url, to: payload)
            try files.place(file.manifest, at: manifest)
            return verified ? .verified(capture) : .kept(capture)
        } catch {
            let failure = error as? KnotError ?? .writeFailed
            log.failure(failure.about(capture: capture), "watch_inbox_place_failed")
            return .rejected
        }
    }
}
