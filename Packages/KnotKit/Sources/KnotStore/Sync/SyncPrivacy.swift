import CryptoKit
import Foundation
import KnotCore

struct SyncPrivacy: Sendable {
    static let processInstallID = UUID()
    private let accountKey: SymmetricKey
    private let archiveKey: SymmetricKey

    init(installID: UUID) {
        accountKey = SymmetricKey(data: Data(installID.uuidString.utf8))
        archiveKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: accountKey, info: Data("KnotStore sync archives".utf8), outputByteCount: 32)
    }

    func partition(_ recordName: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(recordName.utf8), using: accountKey)
            .map { String(format: "%02x", $0) }.joined()
    }

    // Engine state and CloudKit archives can themselves contain the user record name.
    func seal(_ data: Data?) throws -> Data? {
        guard let data else { return nil }
        guard let bytes = try AES.GCM.seal(data, using: archiveKey).combined else {
            throw KnotError.unexpected
        }
        return bytes
    }

    func open(_ data: Data?) throws -> Data? {
        guard let data else { return nil }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: archiveKey)
    }
}
