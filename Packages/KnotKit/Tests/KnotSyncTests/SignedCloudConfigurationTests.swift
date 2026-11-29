import Foundation
import KnotCore
import Testing

@testable import KnotSync

struct SignedCloudConfigurationTests {
    @Test(arguments: ["Development", "Production"])
    func readsTheSignedEnvironmentFromTheExecutableSlot(environment: String) throws {
        let identifier = "iCloud.test.knot"
        let entitlements: [String: Any] = [
            "com.apple.developer.icloud-container-identifiers": [identifier],
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.icloud-container-environment": environment,
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
        let executable = signedExecutable(plist)
        let values = try #require(MachOEntitlements.read(executable))
        let signed = try #require(SignedCloudConfiguration(identifier: identifier, entitlements: values))
        #expect(signed.environment.rawValue == environment.lowercased())
        #expect(SignedCloudConfiguration(identifier: "iCloud.test.other", entitlements: values) == nil)
        #expect(SignedCloudConfiguration(identifier: identifier, entitlements: [:]) == nil)
        #expect(MachOEntitlements.read(Data(executable.dropLast())) == nil)
    }

    @Test(arguments: ["aps-environment", "com.apple.developer.aps-environment"])
    func missingCloudEnvironmentRequiresDevelopmentPush(_ key: String) {
        let id = "iCloud.test.knot"
        var signed: [String: Any] = [
            "com.apple.developer.icloud-container-identifiers": [id],
            "com.apple.developer.icloud-services": ["CloudKit"],
        ]
        #expect(SignedCloudConfiguration(identifier: id, entitlements: signed) == nil)
        signed[key] = "production"
        #expect(SignedCloudConfiguration(identifier: id, entitlements: signed) == nil)
        signed[key] = "development"
        #expect(SignedCloudConfiguration(identifier: id, entitlements: signed)?.environment == .development)
        signed["com.apple.developer.icloud-container-environment"] = "Production"
        #expect(SignedCloudConfiguration(identifier: id, entitlements: signed)?.environment == .production)
    }

    @Test func hostedTestProcessCannotConstructCloudKit() {
        let test = ProcessSigns(environment: [ProcessSigns.testEnvironment[0]: "synthetic"])
        #expect(!KnotSyncLive.permitsCloudKit(in: test))
        #expect(KnotSyncLive.permitsCloudKit(in: ProcessSigns(environment: [:])))
    }

    private func signedExecutable(_ plist: Data) -> Data {
        let signatureSize = 28 + plist.count
        var data = words([0xfeed_facf, 0x0100_000c, 0, 2, 1, 16, 0, 0], bigEndian: false)
        data += words([0x1d, 16, 48, UInt32(signatureSize)], bigEndian: false)
        data += words([0xfade_0cc0, UInt32(signatureSize), 1, 5, 20, 0xfade_7171, UInt32(plist.count + 8)])
        return data + plist
    }

    private func words(_ values: [UInt32], bigEndian: Bool = true) -> Data {
        values.reduce(into: Data()) { bytes, value in
            var word = bigEndian ? value.bigEndian : value.littleEndian
            bytes.append(withUnsafeBytes(of: &word) { Data($0) })
        }
    }
}
