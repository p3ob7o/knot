import Foundation
import KnotCore
import KnotFakes
import KnotTestSupport
import Testing

@testable import KnotLink

@Suite struct LiveLinkTests {
    struct ErrorCase: Sendable {
        let domain: String
        let code: Int
        let failure: LinkFailure

        init(_ code: Int, _ failure: LinkFailure, domain: String = "WCErrorDomain") {
            self.domain = domain
            self.code = code
            self.failure = failure
        }
    }

    @Test(arguments: [
        ErrorCase(7001, .deliveryFailed), ErrorCase(7002, .deliveryFailed), ErrorCase(7003, .deliveryFailed),
        ErrorCase(7004, .linkNotReady), ErrorCase(7005, .counterpartMissing), ErrorCase(7006, .counterpartMissing),
        ErrorCase(7007, .deliveryFailed), ErrorCase(7008, .deliveryFailed), ErrorCase(7009, .deliveryFailed),
        ErrorCase(7010, .deliveryFailed), ErrorCase(7011, .deliveryFailed), ErrorCase(7012, .deliveryFailed),
        ErrorCase(7013, .outboxFileMissing), ErrorCase(7014, .deliveryFailed), ErrorCase(7015, .counterpartFull),
        ErrorCase(7016, .linkNotReady), ErrorCase(7017, .deliveryFailed), ErrorCase(7018, .counterpartMissing),
        ErrorCase(7019, .deliveryFailed), ErrorCase(7999, .deliveryFailed),
        ErrorCase(4097, .deliveryFailed, domain: NSCocoaErrorDomain),
        ErrorCase(7013, .deliveryFailed, domain: "UnclassifiedTransport"),
    ])
    func mapsTransportErrors(_ example: ErrorCase) {
        #expect(
            LinkPayload.failure(domain: example.domain, watchDomain: "WCErrorDomain", code: example.code)
                == example.failure)
    }

    @Test(arguments: [true, false])
    func contextContainsOnlyTheWindowAndOptionalAnchor(_ hasAnchor: Bool) throws {
        let date = hasAnchor ? Date(timeIntervalSinceReferenceDate: 25) : nil
        let context = LinkContext(joinableCaptureEndedAt: date, window: .default)
        let encoded = LinkPayload.context(context)
        let keys: Set<String> = hasAnchor ? ["windowSeconds", "joinableCaptureEndedAt"] : ["windowSeconds"]
        #expect(Set(encoded.keys) == keys)
        #expect(encoded["windowSeconds"] as? Int == 300)
        let bytes = try PropertyListSerialization.data(fromPropertyList: encoded, format: .binary, options: 0)
        let decoded = try #require(
            PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
        #expect(LinkPayload.context(decoded) == context)
    }

    @Test(arguments: [true, false])
    func acknowledgementSettlesRegardlessOfSenderCompletionOrder(_ ackFirst: Bool) async throws {
        let harness = LinkHarness()
        let (link, _) = harness.launchWatch()
        let capture = try await harness.sendNew(on: link)
        await harness.settle(link)

        let transfer = try #require(harness.outstanding(capture).first)
        harness.system.holdsEvents = true
        #expect(harness.system.finish(capture, as: .arrives))
        let ack = LinkEvent.message(.acknowledgement(capture))
        let finish = LinkEvent.fileFinished(captureID: capture, attempt: transfer.attempt, failure: nil)
        #expect(Set(harness.system.held()) == [ack, finish])
        let first = ackFirst ? ack : finish
        let second = ackFirst ? finish : ack
        harness.system.releaseHeld { _ in [first] }
        await harness.settle(link)
        #expect(harness.inOutbox(capture) == !ackFirst)
        harness.system.releaseHeld { _ in [second, ack, finish] }
        await harness.settle(link)
        await SuiteWait.until("acknowledgement reported") { harness.acknowledgementsSeen == [capture] }
        #expect(!harness.inOutbox(capture))
        #expect(harness.outstanding(capture).isEmpty)
        #expect(harness.acknowledgementsSeen == [capture])
        #expect(harness.system.timesQueued(capture) == 1)
    }

    @Test func repeatedFailureWaitsForAnotherTrigger() async throws {
        let harness = LinkHarness()
        let (link, _) = harness.launchWatch()
        let capture = try await harness.sendNew(on: link)
        await harness.settle(link)

        for _ in 0..<2 {
            #expect(harness.system.finish(capture, as: .fails(.deliveryFailed)))
            await harness.settle(link)
        }
        #expect(harness.outstanding(capture).isEmpty)
        #expect(harness.system.timesQueued(capture) == 2)
        #expect(await link.states()[capture] == .waiting)
        await link.resume(.appForeground)
        await harness.settle(link)
        #expect(harness.system.timesQueued(capture) == 3)
        #expect(harness.outstanding(capture).count == 1)
    }

    @Test func theThirdDamagedDeliveryIsKeptAndAnIntactDeliveryIsAcknowledgedBeforeIngest() async throws {
        let harness = LinkHarness()
        let (link, _) = harness.launchWatch()
        let transport = harness.system.launch(.phone)
        let (manifest, url) = try harness.convertedRecording()
        let capture = manifest.captureID
        let intact = try Data(contentsOf: url)
        let payload = harness.locations.inboxPayload(capture, kind: .voice)
        let savedManifest = harness.locations.inboxManifest(capture)
        let ingested = Box<[(CaptureID, Bool)]>([])
        let phone = PhoneWatchLink(transport: transport, locations: harness.locations, layer: PosixFileLayer()) { id in
            let ackWasQueued = harness.system.held().contains(.message(.acknowledgement(id)))
            ingested.update { $0.append((id, ackWasQueued)) }
        }
        await phone.activate()
        try await link.send(manifest, file: url)
        await harness.settle(link)
        harness.system.holdsEvents = true

        for mismatch in 1...3 {
            #expect(harness.system.finish(capture, as: .arrivesDamaged))
            #expect(!harness.system.held().contains(.message(.acknowledgement(capture))))
            #expect(FileManager.default.fileExists(atPath: payload.path) == (mismatch == 3))
            #expect(FileManager.default.fileExists(atPath: savedManifest.path) == (mismatch == 3))
            harness.system.releaseHeld()
            await harness.settle(link)
            await link.resume(.appForeground)
        }
        await SuiteWait.until("damaged receipt reached ingest") { ingested.value.count == 1 }
        #expect(try Data(contentsOf: payload) != intact)
        #expect(harness.system.finish(capture, as: .arrives))
        await SuiteWait.until("verified receipt reached ingest") { ingested.value.count == 2 }
        #expect(ingested.value.map { $0.0 } == [capture, capture])
        #expect(ingested.value.map { $0.1 } == [false, true])
        #expect(try Data(contentsOf: payload) == intact)
        #expect(try CaptureManifest.decode(Data(contentsOf: savedManifest)).payloadSHA256 == sha256(intact))
        harness.system.releaseHeld()
        await harness.settle(link)
        #expect(!harness.inOutbox(capture))
        withExtendedLifetime(phone) {}
    }
}
