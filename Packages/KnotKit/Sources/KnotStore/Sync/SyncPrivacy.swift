import CryptoKit
import Foundation
import KnotCore

struct SyncPrivacy: Sendable {
    static let processInstallID = UUID()
    private static let opaqueFieldsFormat = Data("Knot opaque fields v1\0".utf8)
    private let accountKey: SymmetricKey
    private let archiveKey: SymmetricKey
    private let payloadKey: SymmetricKey

    init(installID: UUID, storeSecret: StoreSecret) {
        accountKey = SymmetricKey(data: Data(installID.uuidString.utf8))
        archiveKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: accountKey, info: Data("KnotStore sync archives".utf8), outputByteCount: 32)
        payloadKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(storeSecret.bytes)),
            info: Data("KnotStore opaque payloads".utf8), outputByteCount: 32)
    }

    func partition(_ recordName: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(recordName.utf8), using: accountKey)
            .map { String(format: "%02x", $0) }.joined()
    }

    // Engine state and CloudKit archives can themselves contain the user record name.
    func seal(_ data: Data?) throws -> Data? {
        guard let data else { return nil }
        return try seal(data, using: archiveKey)
    }

    func open(_ data: Data?) throws -> Data? {
        guard let data else { return nil }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: archiveKey)
    }

    // Like note text, retained payloads belong to the store and survive an install change.
    func sealPayload(_ data: Data) throws -> Data {
        try seal(data, using: payloadKey)
    }

    func openPayload(_ sealed: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: payloadKey)
    }

    func sealOpaqueFields(_ fields: Data?) throws -> Data? {
        guard let fields else { return nil }
        return try Self.opaqueFieldsFormat + sealPayload(fields)
    }

    func openOpaqueFields(_ sealed: Data?) throws -> Data? {
        guard let sealed else { return nil }
        if sealed.starts(with: Self.opaqueFieldsFormat) {
            return try openPayload(sealed.dropFirst(Self.opaqueFieldsFormat.count))
        }
        // Pre-release stores used the install key. If it is gone, those archives
        // cannot be recovered. A damaged store-key payload still fails the operation.
        return try? open(sealed)
    }

    func upgradeOpaqueFields(_ sealed: Data) throws -> Data? {
        if sealed.starts(with: Self.opaqueFieldsFormat) { return sealed }
        return try sealOpaqueFields(openOpaqueFields(sealed))
    }

    private func seal(_ data: Data, using key: SymmetricKey) throws -> Data {
        guard let bytes = try AES.GCM.seal(data, using: key).combined else { throw KnotError.unexpected }
        return bytes
    }
}
