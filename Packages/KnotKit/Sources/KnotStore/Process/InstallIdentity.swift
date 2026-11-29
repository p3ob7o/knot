import Foundation
import KnotCore
import Security

/// An installation UUID stored in the device-only data-protection Keychain.
public struct KeychainInstallIdentity: InstallIdentity {
    private let read: @Sendable () -> (OSStatus, Data?)
    private let add: @Sendable (Data) -> OSStatus

    public init(service: String) {
        read = {
            var item: CFTypeRef?
            var query = Self.query(service)
            query[kSecReturnData as String] = true
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            return (status, item as? Data)
        }
        add = { data in
            var attributes = Self.query(service)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(attributes as CFDictionary, nil)
        }
    }

    init(read: @escaping @Sendable () -> (OSStatus, Data?), add: @escaping @Sendable (Data) -> OSStatus) {
        self.read = read
        self.add = add
    }

    public func installID() throws(KnotError) -> UUID {
        let (status, data) = read()
        if status != errSecItemNotFound { return try Self.decode(status, data) }
        let made = UUID()
        let inserted = add(Data(made.uuidString.utf8))
        if inserted == errSecSuccess { return made }
        if inserted == errSecDuplicateItem {
            let (status, data) = read()
            return try Self.decode(status, data)
        }
        throw Self.error(inserted)
    }

    private static func query(_ service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "install-id",
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private static func decode(_ status: OSStatus, _ data: Data?) throws(KnotError) -> UUID {
        guard status == errSecSuccess else { throw error(status) }
        guard let data, let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) else {
            throw KnotError.unexpected
        }
        return id
    }

    private static func error(_ status: OSStatus) -> KnotError {
        (status == errSecInteractionNotAllowed ? KnotError.deviceLocked : .unexpected)
            .with(ErrorContext(engineCode: Int(status)))
    }

    static func forAppProcess() -> Self? {
        appService(
            bundleExtension: Bundle.main.bundleURL.pathExtension, identifier: Bundle.main.bundleIdentifier,
            signs: ProcessSigns.current
        ).map { Self(service: $0) }
    }

    static func appService(bundleExtension: String, identifier: String?, signs: ProcessSigns) -> String? {
        guard bundleExtension == "app", let identifier, !signs.holds(.test) else { return nil }
        return identifier + ".install"
    }
}

/// Standalone store tools and test hosts have no application Keychain.
struct StoreInstallIdentity: InstallIdentity {
    let id: UUID
    func installID() throws(KnotError) -> UUID { id }
}
