import Foundation
import Testing

import MatrixKitCrypto
import MatrixKitTesting
@testable import MatrixKit

/// Resolving the device that encrypted a room event, with its
/// cross-signing status (MSC4153), against published keys.
///
/// Exercised registry endpoints: `POST /keys/upload`, `POST /keys/query`,
/// `POST /keys/device_signing/upload`, `POST /keys/signatures/upload`.
@Suite("SenderDevice")
struct SenderDeviceTests {
    static let alice = UserId(unchecked: "@alice:test")

    /// Publish a self-signed ALICEDEVICE record, optionally cross-signed.
    private func publishDevice(
        _ harness: Harness, crossSign: Bool
    ) async throws -> (olm: OlmConnector, device: DeviceKeys) {
        let (keys, _, _) = await harness.keyClient()
        let material = DeviceIdentityKeys.generate()
        let device = try material.deviceKeys(userId: Self.alice.value, deviceId: "ALICEDEVICE")
        _ = try await keys.uploadDeviceKeys(UploadDeviceKeysRequest(deviceKeys: device))
        if crossSign {
            let (signing, _, _) = await harness.crossSigning()
            _ = await signing.generate()
            try await signing.upload()
            _ = try await signing.signDevice(userId: Self.alice, deviceId: DeviceId("ALICEDEVICE"))
        }
        return (OlmConnector(keys: keys, sender: FakeSender()), device)
    }

    struct LookupCase: Sendable, CustomTestStringConvertible {
        var name: String
        var crossSign: Bool
        var wrongCurve: Bool
        var wrongEd25519: Bool
        /// Expected `isCrossSigned`, or nil when no device should match.
        var expected: Bool?
        var testDescription: String { name }
    }

    static let lookupCases: [LookupCase] = [
        LookupCase(
            name: "self-signed only", crossSign: false, wrongCurve: false,
            wrongEd25519: false, expected: false),
        LookupCase(
            name: "cross-signed by the owner", crossSign: true, wrongCurve: false,
            wrongEd25519: false, expected: true),
        LookupCase(
            name: "unknown Curve25519 key", crossSign: true, wrongCurve: true,
            wrongEd25519: false, expected: nil),
        LookupCase(
            name: "Ed25519 key that does not match the device", crossSign: true,
            wrongCurve: false, wrongEd25519: true, expected: nil),
    ]

    @Test("Lookups match both keys and report cross-signing", arguments: lookupCases)
    func lookup(_ c: LookupCase) async throws {
        try await withHarness { harness in
            let (olm, device) = try await publishDevice(harness, crossSign: c.crossSign)
            let curve = try #require(device.keys["curve25519:ALICEDEVICE"])
            let ed25519 = try #require(device.keys["ed25519:ALICEDEVICE"])
            let found = try await olm.senderDevice(
                of: Self.alice,
                curve25519: c.wrongCurve ? "not-a-key" : curve,
                ed25519: c.wrongEd25519 ? "not-a-key" : ed25519)
            #expect(found?.isCrossSigned == c.expected)
            if c.expected != nil {
                #expect(found?.deviceId == DeviceId("ALICEDEVICE"))
                #expect(found?.ed25519 == ed25519)
            }
        }
    }

    @Test("A self-signing key not signed by the master key breaks the chain")
    func tamperedSelfSigningKey() async throws {
        try await withHarness { harness in
            _ = try await publishDevice(harness, crossSign: true)
            let (signing, _, _) = await harness.crossSigning()
            let fetched = try await signing.fetchKeys(users: [Self.alice])
            let master = try #require(fetched.masterKeys?[Self.alice.value]?.keys
                .first(where: { $0.key.hasPrefix("ed25519:") })?.value)
            var selfSigning = try #require(fetched.selfSigningKeys?[Self.alice.value])
            #expect(CrossSigning.crossSigningKeySignatureValid(selfSigning, masterKey: master))
            selfSigning.usage = ["self_signing", "tampered"]
            #expect(!CrossSigning.crossSigningKeySignatureValid(selfSigning, masterKey: master))
        }
    }

    @Test("The facade resolves an event's device from its encryption info")
    func facadeResolves() async throws {
        try await withHarness { harness in
            let (_, device) = try await publishDevice(harness, crossSign: true)
            let client = await MatrixClient.restore(
                homeserver: await harness.baseURL, userId: Self.alice,
                deviceId: DeviceId("ALICEDEVICE"), accessToken: "harness-token-alice")
            let room = RoomId(unchecked: "!room:test")
            var event = MessageEvent(
                type: "m.rtc.member", eventId: EventId(unchecked: "$e"),
                sender: Self.alice, originServerTs: 1, content: [:])
            // Plaintext events have no sending device.
            #expect(try await client.senderDevice(of: event, in: room) == nil)
            // A session of unknown origin is unauthenticated.
            event.encryptionInfo = EventEncryptionInfo(
                sessionId: "s", senderCurve25519: nil, senderEd25519: nil, isForwarded: false)
            #expect(try await client.senderDevice(of: event, in: room) == nil)
            event.encryptionInfo?.senderCurve25519 = device.keys["curve25519:ALICEDEVICE"]
            event.encryptionInfo?.senderEd25519 = device.keys["ed25519:ALICEDEVICE"]
            let found = try await client.senderDevice(of: event, in: room)
            #expect(found?.deviceId == DeviceId("ALICEDEVICE"))
            #expect(found?.isCrossSigned == true)
            try? await client.transport.shutdown()
        }
    }
}
