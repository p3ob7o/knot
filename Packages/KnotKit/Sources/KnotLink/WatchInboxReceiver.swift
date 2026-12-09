import CryptoKit
import Darwin
import Foundation
import KnotCore
import Synchronization

/// Copies a delivered file into the durable inbox before the session removes its temporary file.
final class WatchInboxReceiver: Sendable {
    /// Upper bound for an incoming Watch audio payload: more than twice a 30-minute 64 kbps AAC
    /// recording (~15 MB), preventing an arbitrarily large corrupted file from exhausting memory.
    static let defaultMaxPayloadBytes: Int64 = 32 * 1024 * 1024

    enum Receipt: Equatable, Sendable {
        case verified(CaptureID)
        case kept(CaptureID)
        case rejected
    }

    private let locations: StoreLocations
    private let layer: any FileLayer
    private let files: DurableFile
    private let receiptLock = Mutex(())
    private let log: KnotLog
    private let maxPayloadBytes: Int64

    init(
        locations: StoreLocations, layer: any FileLayer, log: KnotLog = KnotLog(.link),
        maxPayloadBytes: Int64 = WatchInboxReceiver.defaultMaxPayloadBytes
    ) {
        self.locations = locations
        self.layer = layer
        self.log = log
        self.maxPayloadBytes = maxPayloadBytes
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
                do {
                    guard let data = try readBounded(file.url, capture: capture) else {
                        log.capture(capture, "watch_inbox_payload_too_large", level: .error)
                        return .rejected
                    }
                    return preserve(data, manifest: file.manifest, capture: capture, verified: false)
                } catch {
                    log.failure(error.about(capture: capture), "watch_inbox_read_failed")
                    return .rejected
                }
            }
            if let capture = error.context.captureID ?? file.metadataCaptureID {
                log.capture(capture, "watch_inbox_manifest_decode_failed", level: .error)
            } else {
                log.log(.error, "watch_inbox_manifest_decode_failed")
            }
            return .rejected
        }
        let capture = manifest.captureID
        guard manifest.kind == .voice, manifest.origin.surface == .watch, manifest.endedAt != nil,
            let expected = manifest.payloadSHA256
        else {
            log.capture(capture, "watch_inbox_invalid_manifest", level: .error)
            return .rejected
        }
        if let declared = manifest.payloadByteCount {
            if declared < 0 {
                log.capture(capture, "watch_inbox_invalid_manifest", level: .error)
                return .rejected
            }
            if declared > maxPayloadBytes {
                log.capture(capture, "watch_inbox_payload_too_large", level: .error)
                return .rejected
            }
        }
        let counter = locations.sharedRoot.appending(path: "WatchMismatchCounts", directoryHint: .isDirectory)
            .appending(path: capture.description, directoryHint: .notDirectory)
        do throws(KnotError) {
            guard let data = try readBounded(file.url, capture: capture) else {
                log.capture(capture, "watch_inbox_payload_too_large", level: .error)
                return .rejected
            }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if digest == expected {
                if let byteCount = manifest.payloadByteCount, byteCount != Int64(data.count) {
                    log.capture(capture, "watch_inbox_byte_count_mismatch", level: .error)
                    return .rejected
                }
                let receipt = preserve(data, manifest: file.manifest, capture: capture, verified: true)
                if case .verified = receipt { clearCounter(counter, capture: capture) }
                return receipt
            }
            if layer.entryKind(locations.inboxPayload(capture, kind: .voice)) != nil,
                layer.entryKind(locations.inboxManifest(capture)) != nil
            {
                clearCounter(counter, capture: capture)
                log.capture(capture, "watch_inbox_damaged_retry_rejected")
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
            let receipt = preserve(data, manifest: file.manifest, capture: capture, verified: false)
            if case .kept = receipt { clearCounter(counter, capture: capture) }
            return receipt
        } catch {
            log.failure(error.about(capture: capture), "watch_inbox_read_failed")
            return .rejected
        }
    }

    /// Reads at most `maxPayloadBytes` from `url`. Returns `nil` when the file is larger.
    /// Any real file on disk is size-checked with `fstat` and streamed in 1 MiB chunks before
    /// allocation, regardless of the destination `FileLayer`, so wrapper layers cannot bypass
    /// the memory bound. Virtual test layers without a backing path fall back to `layer.read`.
    private func readBounded(_ url: URL, capture: CaptureID) throws(KnotError) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let data = try layer.read(url)
            return Int64(data.count) <= maxPayloadBytes ? data : nil
        }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var info = stat()
            if fstat(handle.fileDescriptor, &info) == 0, info.st_size > maxPayloadBytes {
                return nil
            }
            var data = Data()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                if Int64(data.count) + Int64(chunk.count) > maxPayloadBytes { return nil }
                data.append(chunk)
            }
            return data
        } catch {
            throw KnotError.writeFailed.with(ErrorContext(captureID: capture, posixError: Self.posixError(from: error)))
        }
    }

    private static func posixError(from error: any Error) -> Int32 {
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return Int32(nsError.code) }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
            underlying.domain == NSPOSIXErrorDomain
        {
            return Int32(underlying.code)
        }
        return EIO
    }

    private func clearCounter(_ url: URL, capture: CaptureID) {
        do {
            try files.remove(url)
        } catch {
            log.failure(error.about(capture: capture), "watch_inbox_counter_remove_failed")
        }
    }

    private func preserve(_ data: Data, manifest: Data, capture: CaptureID, verified: Bool) -> Receipt {
        let payload = locations.inboxPayload(capture, kind: .voice)
        let destination = locations.inboxManifest(capture)
        do {
            // Keep the first damaged copy, and never replace good bytes with a damaged retry.
            if !verified, layer.entryKind(payload) != nil, layer.entryKind(destination) != nil {
                log.capture(capture, "watch_inbox_damaged_retry_rejected")
                return .rejected
            }
            try files.place(data, at: payload)
            try files.place(manifest, at: destination)
            log.capture(capture, verified ? "watch_inbox_verified" : "watch_inbox_kept")
            return verified ? .verified(capture) : .kept(capture)
        } catch {
            log.failure(error.about(capture: capture), "watch_inbox_place_failed")
            return .rejected
        }
    }
}
