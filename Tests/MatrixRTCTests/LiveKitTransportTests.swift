import Foundation
import Testing
import MatrixKit
import MatrixKitTesting
@testable import MatrixRTC

/// The LiveKit transport (MSC4195): identities, SFU discovery, tokens,
/// delegated leaves, and which SFUs to publish on and connect to.
///
/// Exercised registry endpoints: `GET /v1/rtc/transports`,
/// `POST /v1/rtc/livekit/get_token`,
/// `POST /v1/rtc/livekit/delegate_delayed_leave`,
/// `PUT /v3/rooms/{roomId}/delayed_event/{eventType}/{txnId}`,
/// `PUT /v3/rooms/{roomId}/send/{eventType}/{txnId}`.
@Suite("LiveKitTransport")
struct LiveKitTransportTests {
    static let room = RoomId(unchecked: "!room:test")

    private func client(_ harness: Harness) async -> MatrixClient {
        await MatrixClient.restore(
            homeserver: await harness.baseURL, userId: UserId(unchecked: "@alice:test"),
            deviceId: DeviceId("ALICEDEVICE"), accessToken: "harness-token-alice")
    }

    // MARK: - Identity

    @Test("Participant identities match the MSC4195 test vector")
    func identityVector() {
        #expect(LiveKitTransportRules.participantIdentity(
            sender: UserId(unchecked: "@alice:example.com"), memberId: "memberABC")
            == "M3VnsLXrkbxIDINXO64u8PZzFyD9ZYFiQULR2dshWYs")
    }

    @Test("Identities differ per sender and member ID")
    func identityInputs() {
        let base = LiveKitTransportRules.participantIdentity(
            sender: UserId(unchecked: "@alice:x"), memberId: "m1")
        #expect(base != LiveKitTransportRules.participantIdentity(
            sender: UserId(unchecked: "@bob:x"), memberId: "m1"))
        #expect(base != LiveKitTransportRules.participantIdentity(
            sender: UserId(unchecked: "@alice:x"), memberId: "m2"))
        #expect(!base.contains("="))
    }

    // MARK: - Endpoints

    @Test("Discovery keeps stable m.livekit transports in server order")
    func discovery() async throws {
        try await withHarness { harness in
            await harness.world.setStableRTCTransports([
                ["type": .string("m.livekit"), "url": .string("wss://sfu-a.test")],
                ["type": .string("livekit"), "url": .string("wss://legacy.test")],
                ["type": .string("m.other")],
                ["type": .string("m.livekit"), "url": .string("https://not-ws.test")],
                ["type": .string("m.livekit"), "url": .string("wss://sfu-b.test")],
            ])
            let client = await client(harness)
            let service = LiveKitService(client: client)
            let transports = try await service.localTransports()
            #expect(transports.map(\.url.absoluteString) == ["wss://sfu-a.test", "wss://sfu-b.test"])
            try? await client.transport.shutdown()
        }
    }

    @Test("Token requests name the SFU, slot, and member", arguments: [
        String?.none, String?.some("bob.test"),
    ])
    func tokenRequest(_ serverName: String?) async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let service = LiveKitService(client: client)
            let jwt = try await service.token(
                for: LiveKitSFU(url: try #require(URL(string: "wss://sfu.test")), serverName: serverName),
                roomId: Self.room, slotId: CallApplication.slotId, memberId: "m1")
            #expect(jwt == "livekit-jwt-1")
            let body = try #require(await harness.world.recordedLiveKitTokenRequests().first)
            #expect(body["url"] == .string("wss://sfu.test"))
            #expect(body["room_id"] == .string(Self.room.value))
            #expect(body["slot_id"] == .string("m.call#room"))
            #expect(body["member_id"] == .string("m1"))
            #expect(body["server_name"] == serverName.map(AnyCodable.string))
            try? await client.transport.shutdown()
        }
    }

    @Test("A membership delegates its leave to the homeserver end to end")
    func delegationEndToEnd() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let service = LiveKitService(client: client)
            let sfu = try #require(URL(string: "wss://sfu.test"))
            let membership = RTCSlotMembership(
                transport: client, roomId: Self.room, slotId: CallApplication.slotId,
                application: CallApplication().application, transports: nil, encrypted: false,
                delegation: .init { memberId, delayId in
                    try await service.delegateDelayedLeave(
                        sfuURL: sfu, roomId: Self.room, slotId: CallApplication.slotId,
                        memberId: memberId, delayId: delayId)
                },
                sleep: { _ in throw CancellationError() })
            try await membership.join()
            #expect(await membership.isDelegated)
            let delegation = try #require(await harness.world.recordedLiveKitDelegations().first)
            #expect(delegation["delay_id"] == (await membership.leaveDelayId).map(AnyCodable.string))
            #expect(delegation["member_id"] == .string(await membership.member.memberId))
            #expect(delegation["url"] == .string("wss://sfu.test"))
            let delayId = try #require(await membership.leaveDelayId)
            #expect(await harness.world.stableDelayedEvent(delayId)?.delayMs == 3_600_000)
            try await membership.leave()
            try? await client.transport.shutdown()
        }
    }

    @Test("A refused delegation surfaces the server's error")
    func delegationRefused() async throws {
        try await withHarness { harness in
            await harness.world.setDelegationError("M_INVALID_PARAM")
            let client = await client(harness)
            let service = LiveKitService(client: client)
            await #expect(throws: MatrixError.serverError(
                code: "M_INVALID_PARAM", message: "Delegation refused", retryAfter: nil)) {
                try await service.delegateDelayedLeave(
                    sfuURL: try #require(URL(string: "wss://sfu.test")), roomId: Self.room,
                    slotId: CallApplication.slotId, memberId: "m1", delayId: "d")
            }
            try? await client.transport.shutdown()
        }
    }

    // MARK: - Publishing and subscribing

    static func member(_ sender: String, _ memberId: String, transports: [[String: AnyCodable]])
        -> RTCJoinedMember
    {
        RTCJoinedMember(
            sender: UserId(unchecked: sender),
            member: RTCMember(
                slotId: CallApplication.slotId, memberId: memberId, membership: .join,
                application: CallApplication().application,
                transports: RTCTransports(
                    published: transports.compactMap(RTCTransport.init),
                    canSubscribe: [LiveKitTransport.type])),
            eventId: EventId(unchecked: "$\(memberId)"), expiresAt: .distantFuture,
            encryptionInfo: nil)
    }

    static let local = LiveKitTransport(url: URL(string: "wss://sfu.alice.test")!)
    static let bobOwn = member("@bob:bob.test", "b1", transports: [
        ["type": .string("m.livekit"), "url": .string("wss://sfu.bob.test")],
    ])
    static let carolOnBob = member("@carol:carol.test", "c1", transports: [
        ["type": .string("m.livekit"), "url": .string("wss://sfu.bob.test"),
         "server_name": .string("bob.test")],
    ])
    static let legacyOnly = member("@dan:dan.test", "d1", transports: [
        ["type": .string("livekit"), "url": .string("wss://sfu.dan.test")],
    ])

    struct PublishCase: Sendable, CustomTestStringConvertible {
        var name: String
        var local: [LiveKitTransport]
        var members: [RTCJoinedMember]
        var url: String?
        var serverName: String?
        var testDescription: String { name }
    }

    static let publishCases: [PublishCase] = [
        PublishCase(
            name: "a local SFU is preferred", local: [local], members: [bobOwn],
            url: "wss://sfu.alice.test", serverName: nil),
        PublishCase(
            name: "without one, a member's SFU is used with its owner's name",
            local: [], members: [bobOwn], url: "wss://sfu.bob.test", serverName: "bob.test"),
        PublishCase(
            name: "an explicit server_name is kept",
            local: [], members: [carolOnBob], url: "wss://sfu.bob.test", serverName: "bob.test"),
        PublishCase(
            name: "pre-stable transports are not usable", local: [], members: [legacyOnly],
            url: nil, serverName: nil),
        PublishCase(name: "no SFU anywhere", local: [], members: [], url: nil, serverName: nil),
    ]

    @Test("Publishing prefers a local SFU (MSC4195)", arguments: publishCases)
    func publishChoice(_ c: PublishCase) {
        let chosen = LiveKitTransportRules.publishTransport(local: c.local, members: c.members)
        #expect(chosen?.url.absoluteString == c.url)
        #expect(chosen?.serverName == c.serverName)
    }

    @Test("Connections cover every publisher's SFU once, ours first")
    func connectionTargets() {
        let targets = LiveKitTransportRules.connectionTargets(
            publishing: Self.local,
            members: [Self.bobOwn, Self.carolOnBob, Self.legacyOnly,
                      Self.member("@erin:alice.test", "e1", transports: [
                          ["type": .string("m.livekit"), "url": .string("wss://sfu.alice.test")],
                      ])],
            ownServerName: "alice.test")
        #expect(targets == [
            LiveKitSFU(url: URL(string: "wss://sfu.alice.test")!, serverName: nil),
            LiveKitSFU(url: URL(string: "wss://sfu.bob.test")!, serverName: "bob.test"),
        ])
    }

    @Test("A remote publish target keeps its owning server for the token")
    func remotePublishTarget() {
        let targets = LiveKitTransportRules.connectionTargets(
            publishing: LiveKitTransport(
                url: URL(string: "wss://sfu.bob.test")!, serverName: "bob.test"),
            members: [Self.bobOwn], ownServerName: "alice.test")
        #expect(targets == [LiveKitSFU(url: URL(string: "wss://sfu.bob.test")!, serverName: "bob.test")])
    }
}
