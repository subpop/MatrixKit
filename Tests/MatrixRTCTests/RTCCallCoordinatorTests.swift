import Foundation
import Synchronization
import Testing
import MatrixKit
import MatrixKitTesting
@testable import MatrixRTC

/// The call coordinator composing slots, memberships, LiveKit, and keys.
@Suite("RTCCallCoordinator")
struct RTCCallCoordinatorTests {
    static let room = RoomId(unchecked: "!room:alice.test")
    static let me = UserId(unchecked: "@me:alice.test")
    static let localSFU = URL(string: "wss://sfu.alice.test")!
    static let bobSFU = URL(string: "wss://sfu.bob.test")!

    // MARK: - Fakes

    actor FakeSource: RTCSessionSource {
        var slots: [String: [String: AnyCodable]] = [
            CallApplication.slotId: CallApplication.openSlot(encryptedRoom: false).content,
        ]
        var entries: [StickyMapEntry] = []
        var unknown: Set<UserId> = []
        var encrypted = false
        var membersRefreshed = 0

        func setSlot(_ slot: RTCSlot) { slots[slot.slotId] = slot.content }
        func setEntries(_ entries: [StickyMapEntry]) { self.entries = entries }
        func setUnknown(_ users: Set<UserId>) { unknown = users }
        func setEncrypted(_ value: Bool) {
            encrypted = value
            slots[CallApplication.slotId] = CallApplication.openSlot(encryptedRoom: value).content
        }

        func slotContents(roomId: RoomId, slotId: String) -> [String: [String: AnyCodable]] { slots }
        func memberEntries(roomId: RoomId, now: Date) -> [StickyMapEntry] { entries }
        func membership(of user: UserId, in roomId: RoomId) -> Membership? {
            unknown.contains(user) ? nil : .join
        }
        func isEncrypted(roomId: RoomId) -> Bool { encrypted }
        func refreshMembers(roomId: RoomId) { membersRefreshed += 1 }
    }

    actor FakeEndpoints: RTCLiveKitEndpoints {
        var local: [LiveKitTransport] = [LiveKitTransport(url: localSFU)]
        var tokenRequests: [LiveKitSFU] = []
        var tokenMemberIds: [String] = []
        var failing: Set<URL> = []
        var delegations = 0

        func setLocal(_ transports: [LiveKitTransport]) { local = transports }
        func setFailing(_ urls: Set<URL>) { failing = urls }

        func localTransports() -> [LiveKitTransport] { local }
        func token(for sfu: LiveKitSFU, roomId: RoomId, slotId: String, memberId: String) throws -> String {
            tokenRequests.append(sfu)
            tokenMemberIds.append(memberId)
            if failing.contains(sfu.url) { throw MatrixError.networkError("down") }
            return "jwt-\(sfu.url.host() ?? "")"
        }
        func delegateDelayedLeave(
            sfuURL: URL, roomId: RoomId, slotId: String, memberId: String, delayId: String
        ) { delegations += 1 }
    }

    actor FakeSignaling: RTCMembershipTransport, RTCKeyTransport {
        var memberSends: [String] = []
        var keySends: [String] = []

        func sendMemberEvent(
            roomId: RoomId, content: [String: AnyCodable], encrypted: Bool, stickyDurationMs: Int
        ) {
            memberSends.append(content["member"]?.objectValue?["membership"]?.stringValue ?? "?")
        }
        func scheduleMemberEvent(
            roomId: RoomId, content: [String: AnyCodable], encrypted: Bool,
            delayMs: Int, stickyDurationMs: Int
        ) -> String { "d\(memberSends.count)" }
        func performDelayedAction(_ action: DelayedEventsClient.Action, delayId: String) {}

        func device(of member: RTCJoinedMember, in roomId: RoomId) -> SenderDevice? {
            SenderDevice(
                userId: member.sender, deviceId: DeviceId("DEV-\(member.member.memberId)"),
                curve25519: "C-\(member.member.memberId)", ed25519: "E-\(member.member.memberId)",
                isCrossSigned: true)
        }
        func sendKey(content: [String: AnyCodable], to user: UserId, device: DeviceId) {
            keySends.append(device.value)
        }
    }

    final class ToDevice: Sendable {
        let pair = AsyncStream<[BasicEvent]>.makeStream()
    }

    struct Fixture {
        let source = FakeSource()
        let endpoints = FakeEndpoints()
        let signaling = FakeSignaling()
        let toDevice = ToDevice()

        func coordinator() -> RTCCallCoordinator {
            let stream = toDevice.pair.stream
            return RTCCallCoordinator(
                configuration: .init(
                    roomId: RTCCallCoordinatorTests.room, ownUserId: RTCCallCoordinatorTests.me,
                    application: CallApplication(intent: .audio)),
                source: source, endpoints: endpoints, membershipTransport: signaling,
                keyTransport: signaling, toDevice: { stream },
                sleep: { _ in throw CancellationError() })
        }
    }

    static func entry(_ sender: String, _ memberId: String, sfu: URL, encrypted: Bool = false)
        -> StickyMapEntry
    {
        let member = RTCMember(
            slotId: CallApplication.slotId, memberId: memberId, membership: .join,
            application: CallApplication().application,
            transports: RTCTransports(
                published: [LiveKitTransport(url: sfu).transport], canSubscribe: [LiveKitTransport.type]))
        let user = UserId(unchecked: sender)
        return StickyMapEntry(
            key: StickyMapKey(roomId: room, sender: user, type: "m.rtc.member", stickyKey: memberId),
            event: MessageEvent(
                type: "m.rtc.member", eventId: EventId(unchecked: "$\(memberId)"), sender: user,
                originServerTs: 1, content: member.content,
                encryptionInfo: encrypted
                    ? EventEncryptionInfo(
                        sessionId: "s", senderCurve25519: "C-\(memberId)",
                        senderEd25519: "E-\(memberId)", isForwarded: false)
                    : nil),
            expiresAt: .distantFuture)
    }

    // MARK: - Join

    @Test("Joining delegates the leave, then authorizes our SFU and every publisher's")
    func join() async throws {
        let f = Fixture()
        await f.source.setEntries([Self.entry("@bob:bob.test", "b1", sfu: Self.bobSFU)])
        let snapshot = try await f.coordinator().join()
        #expect(await f.signaling.memberSends == ["join"])
        #expect(await f.endpoints.delegations == 1)
        #expect(snapshot.connections.map(\.sfu) == [
            LiveKitSFU(url: Self.localSFU, serverName: nil),
            LiveKitSFU(url: Self.bobSFU, serverName: "bob.test"),
        ])
        #expect(snapshot.connections.map(\.isPublishing) == [true, false])
        #expect(snapshot.connections.first?.token == "jwt-sfu.alice.test")
    }

    @Test("Without a local SFU we publish on a member's, without delegation")
    func remotePublish() async throws {
        let f = Fixture()
        await f.endpoints.setLocal([])
        await f.source.setEntries([Self.entry("@bob:bob.test", "b1", sfu: Self.bobSFU)])
        let snapshot = try await f.coordinator().join()
        #expect(await f.endpoints.delegations == 0)
        #expect(snapshot.connections.map(\.sfu) == [LiveKitSFU(url: Self.bobSFU, serverName: "bob.test")])
        #expect(snapshot.connections.first?.isPublishing == true)
    }

    struct FailureCase: Sendable, CustomTestStringConvertible {
        var name: String
        var noSFU: Bool
        var closedSlot: Bool
        var failPublishToken: Bool
        var testDescription: String { name }
    }

    static let failureCases: [FailureCase] = [
        FailureCase(name: "no SFU anywhere", noSFU: true, closedSlot: false, failPublishToken: false),
        FailureCase(name: "slot closed", noSFU: false, closedSlot: true, failPublishToken: false),
        FailureCase(name: "publishing token refused", noSFU: false, closedSlot: false, failPublishToken: true),
    ]

    @Test("Joins fail cleanly", arguments: failureCases)
    func joinFailures(_ c: FailureCase) async throws {
        let f = Fixture()
        if c.noSFU { await f.endpoints.setLocal([]) }
        if c.closedSlot {
            await f.source.setSlot(RTCSlot(
                slotId: CallApplication.slotId, status: .closed, application: nil, encryption: nil))
        }
        if c.failPublishToken { await f.endpoints.setFailing([Self.localSFU]) }
        await #expect(throws: (any Error).self) { try await f.coordinator().join() }
        // A membership is only ever sent when it is then left again.
        let sends = await f.signaling.memberSends
        #expect(sends.isEmpty || sends == ["join", "leave"])
    }

    // MARK: - Lost memberships and rejoin

    /// Our own membership as the session source would report it.
    static func ownEntry(_ memberId: String) -> StickyMapEntry {
        entry(me.value, memberId, sfu: localSFU)
    }

    @Test("A membership that vanishes from the session is reported lost, not ended")
    func vanishedMembership() async throws {
        let f = Fixture()
        let coordinator = f.coordinator()
        let events = await coordinator.events()
        let joined = try await coordinator.join()
        await f.source.setEntries([Self.ownEntry(joined.ownMemberId)])
        await coordinator.refresh()
        // The homeserver fired our delegated leave: we drop out.
        await f.source.setEntries([])
        await coordinator.refresh()
        var lost = false
        for await event in events {
            if case .membershipLost = event { lost = true; break }
            if case .ended = event { break }
        }
        #expect(lost)
    }

    @Test("Rejoining uses a fresh member ID with its own token")
    func rejoinFreshMember() async throws {
        let f = Fixture()
        let coordinator = f.coordinator()
        let first = try await coordinator.join()
        await f.source.setEntries([Self.ownEntry(first.ownMemberId)])
        await coordinator.refresh()
        await f.source.setEntries([])
        await coordinator.refresh()
        let second = try await coordinator.rejoin()
        #expect(second.ownMemberId != first.ownMemberId)
        #expect(await f.endpoints.tokenMemberIds.last == second.ownMemberId)
        // The lost membership sent nothing more; the new one joined.
        #expect(await f.signaling.memberSends == ["join", "join"])
    }

    @Test("Rejoining while the old membership is live leaves it")
    func rejoinLeavesLiveMembership() async throws {
        let f = Fixture()
        let coordinator = f.coordinator()
        try await coordinator.join()
        try await coordinator.rejoin()
        // The old leave runs off the rejoin's path; give it a moment.
        for _ in 0..<200 where await f.signaling.memberSends.count < 3 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await f.signaling.memberSends.sorted() == ["join", "join", "leave"])
    }

    // MARK: - Refresh

    @Test("Refresh authorizes new publishers' SFUs and drops departed ones")
    func refreshConnections() async throws {
        let f = Fixture()
        let coordinator = f.coordinator()
        try await coordinator.join()
        await f.source.setEntries([Self.entry("@bob:bob.test", "b1", sfu: Self.bobSFU)])
        await coordinator.refresh()
        let events = await coordinator.events()
        var iterator = events.makeAsyncIterator()
        guard case .updated(let withBob)? = await iterator.next() else {
            Issue.record("expected a snapshot"); return
        }
        #expect(withBob.connections.count == 2)
        #expect(withBob.member(forParticipantIdentity: LiveKitTransportRules.participantIdentity(
            sender: UserId(unchecked: "@bob:bob.test"), memberId: "b1"))?.member.memberId == "b1")
        #expect(withBob.member(forParticipantIdentity: "stranger") == nil)
        await f.source.setEntries([])
        await coordinator.refresh()
        guard case .updated(let withoutBob)? = await iterator.next() else {
            Issue.record("expected a snapshot"); return
        }
        #expect(withoutBob.connections.map(\.sfu.url) == [Self.localSFU])
    }

    @Test("A closed slot ends the call with slot_closed")
    func slotClosed() async throws {
        let f = Fixture()
        let coordinator = f.coordinator()
        let events = await coordinator.events()
        try await coordinator.join()
        await f.source.setSlot(RTCSlot(
            slotId: CallApplication.slotId, status: .closed, application: nil, encryption: nil))
        await coordinator.refresh()
        var last: RTCCallEvent?
        for await event in events { last = event }
        guard case .ended(.left(_, let code))? = last else {
            Issue.record("expected the call to end"); return
        }
        #expect(code == RTCLeaveReason.Code.slotClosed)
        #expect(await f.signaling.memberSends == ["join", "leave"])
    }

    @Test("Members with unknown room membership trigger a members refresh")
    func unknownMembers() async throws {
        let f = Fixture()
        await f.source.setEntries([Self.entry("@bob:bob.test", "b1", sfu: Self.bobSFU)])
        await f.source.setUnknown([UserId(unchecked: "@bob:bob.test")])
        let snapshot = try await f.coordinator().join()
        #expect(snapshot.members.isEmpty)
        #expect(await f.source.membersRefreshed == 1)
    }

    // MARK: - Encryption

    @Test("Encrypted rooms activate our key and accept members' keys")
    func encryptedKeys() async throws {
        let f = Fixture()
        await f.source.setEncrypted(true)
        await f.source.setEntries([Self.entry("@bob:bob.test", "b1", sfu: Self.bobSFU, encrypted: true)])
        let coordinator = f.coordinator()
        let events = await coordinator.events()
        try await coordinator.join()
        #expect(await f.signaling.keySends == ["DEV-b1"])
        var incoming = BasicEvent(
            type: RTCIdentifier.encryptionKeyEventType, sender: UserId(unchecked: "@bob:bob.test"),
            content: RTCEncryptionKey(
                roomId: Self.room, memberId: "b1", index: 0, key: Data(repeating: 1, count: 32)).content)
        incoming.olmOrigin = OlmOrigin(curve25519: "C-b1", ed25519: "E-b1")
        f.toDevice.pair.continuation.yield([incoming])
        var keys: [RTCKeyEvent] = []
        for await event in events {
            if case .key(let key) = event { keys.append(key) }
            if keys.count == 2 { break }
        }
        #expect(keys.contains { if case .ownKeyActivated = $0 { true } else { false } })
        #expect(keys.contains { if case .remoteKey(let key) = $0 { key.memberId == "b1" } else { false } })
        await coordinator.leave()
    }
}
