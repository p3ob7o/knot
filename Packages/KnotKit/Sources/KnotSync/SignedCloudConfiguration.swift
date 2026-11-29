import Foundation
import KnotStore

#if os(macOS)
    import Security
#endif

struct SignedCloudConfiguration: Sendable {
    let identifier: String
    let environment: SyncEnvironment

    init?(identifier: String, entitlements: [String: Any]) {
        guard identifier.hasPrefix("iCloud."),
            (entitlements["com.apple.developer.icloud-container-identifiers"] as? [String])?.contains(identifier)
                == true,
            (entitlements["com.apple.developer.icloud-services"] as? [String])?.contains("CloudKit") == true
        else { return nil }
        switch entitlements["com.apple.developer.icloud-container-environment"] as? String {
        case "Development": environment = .development
        case "Production": environment = .production
        case nil where entitlements["com.apple.developer.icloud-container-environment"] == nil:
            let push = entitlements["com.apple.developer.aps-environment"] ?? entitlements["aps-environment"]
            guard push as? String == "development" else { return nil }
            environment = .development
        default: return nil
        }
        self.identifier = identifier
    }

    static func read(identifier: String) -> Self? {
        #if targetEnvironment(simulator)
            return nil
        #elseif os(macOS)
            guard let task = SecTaskCreateFromSelf(nil) else { return nil }
            let keys = [
                "com.apple.developer.icloud-container-identifiers",
                "com.apple.developer.icloud-services",
                "com.apple.developer.icloud-container-environment",
                "com.apple.developer.aps-environment",
            ]
            let values = SecTaskCopyValuesForEntitlements(task, keys as CFArray, nil) as? [String: Any] ?? [:]
            return Self(identifier: identifier, entitlements: values)
        #elseif os(iOS)
            // SecTask is unavailable in the public iOS SDK. Read the XML entitlement
            // slot of the app executable's embedded code signature.
            guard let executable = Bundle.main.executableURL,
                let data = try? Data(contentsOf: executable, options: .mappedIfSafe),
                let values = MachOEntitlements.read(data)
            else { return nil }
            return Self(identifier: identifier, entitlements: values)
        #else
            return nil
        #endif
    }
}

enum MachOEntitlements {
    static func read(_ data: Data) -> [String: Any]? {
        let word: (Int, Bool) -> Int? = { offset, bigEndian in
            guard offset >= 0, offset <= data.count - 4 else { return nil }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return Int(bigEndian ? UInt32(bigEndian: value) : UInt32(littleEndian: value))
        }

        let slice: Int
        switch word(0, true) {
        case 0xcafe_babe:  // fat_header and fat_arch
            guard let architectures = word(4, true), architectures <= (data.count - 8) / 20 else { return nil }
            let arm64 = (0..<architectures).map { 8 + $0 * 20 }.first { word($0, true) == 0x0100_000c }
            guard let arm64, let offset = word(arm64 + 8, true) else { return nil }
            slice = offset
        default:
            slice = 0
        }

        guard word(slice, false) == 0xfeed_facf, let count = word(slice + 16, false),
            let bytes = word(slice + 20, false), slice + 32 + bytes <= data.count
        else { return nil }
        let end = slice + 32 + bytes
        var command = slice + 32
        for _ in 0..<count {
            guard command <= end - 8, let size = word(command + 4, false), size >= 8, size <= end - command
            else { return nil }
            if word(command, false) == 0x1d {  // LC_CODE_SIGNATURE
                guard size >= 16, let offset = word(command + 8, false), let blobSize = word(command + 12, false),
                    slice + offset + blobSize <= data.count
                else { return nil }
                return entitlements(in: data, start: slice + offset, size: blobSize) { word($0, true) }
            }
            command += size
        }
        return nil
    }

    private static func entitlements(
        in data: Data, start: Int, size: Int, word: (Int) -> Int?
    ) -> [String: Any]? {
        guard size >= 12, word(start) == 0xfade_0cc0, let length = word(start + 4),
            (12...size).contains(length), let slots = word(start + 8), slots <= (length - 12) / 8
        else { return nil }
        for index in 0..<slots {
            let slot = start + 12 + index * 8
            guard word(slot) == 5, let offset = word(slot + 4), offset <= length - 8 else { continue }
            let blob = start + offset
            guard word(blob) == 0xfade_7171, let size = word(blob + 4), (8...(length - offset)).contains(size)
            else { return nil }
            let plist = try? PropertyListSerialization.propertyList(
                from: data[(blob + 8)..<(blob + size)], format: nil)
            return plist as? [String: Any]
        }
        return nil
    }
}
