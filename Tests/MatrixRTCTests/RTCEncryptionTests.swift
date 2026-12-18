import Foundation
import Synchronization
import Testing
import MatrixKit
@testable import MatrixRTC

/// `m.per_member` encryption (MSC4143, MSC4195 key length): wire format,
/// rotation, recipients, and inbound validation.
@Suite("RTCPerMemberEncryption")
struct RTCEncryptionTests {
    static let room = RoomId(unchecked: "!room:test")
    static let me = UserId(unchecked: "@me:test")
    static let ownMemberId = "own"

    static func device(_ id: String, crossSigned: Bool = true) -> SenderDevice {
        SenderDevice(
            userId: UserId(unchecked: "@\(id):test"), deviceId: DeviceId("DEV-\(id)"),
            curve25519: "C-\(id)", ed25519: "E-\(id)", isCrossSigned: crossSigned)
    }

    static func member(_ id: String) -> RTCJoinedMember {
        RTCJoinedMember(
            sender: UserId(unchecked: "@\(id):test"),
            member: RTCMember(
                slotId: CallApplication.slotId, memberId: id, membership: .join,
                application: CallApplication().application),
            eventId: EventId(unchecked: "$\(id)"), expiresAt: .distantFuture,
            encryptionInfo: EventEncryptionInfo(
                sessionId: "s", senderCurve25519: "C-\(id)", senderEd25519: "E-\(id)",
                isForwarded: false))
    }

    actor FakeTransport: RTCKeyTransport {
        struct Sent: Hashable { var to: String; var index: Int }
        var devices: [String: SenderDevice] = [:]
        var failing: Set<String> = []
        var sent: [Sent] = []
        var keyLengths: Set<Int> = []

        func setDevice(_ id: String, _ device: SenderDevice?) { devices[id] = device }
        func setFailing(_ ids: Set<String>) { failing = ids }
        func clear() { sent.removeAll() }

        func device(of member: RTCJoinedMember, in roomId: RoomId) -> SenderDevice? {
            devices[member.member.memberId]
        }

        func sendKey(content: [String: AnyCodable], to user: UserId, device: DeviceId) throws {
            let id = String(device.value.dropFirst("DEV-".count))
            if failing.contains(id) { throw MatrixError.networkError("offline") }
            let key = try #require(RTCEncryptionKey(content: content))
            sent.append(Sent(to: id, index: key.index))
            keyLengths.insert(key.key.count)
        }
    }

    final class TestClock: Sendable {
        private let date = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
        func advance(by seconds: TimeInterval) { date.withLock { $0.addTimeInterval(seconds) } }
        var now: Date { date.withLock { $0 } }
    }

    private func manager(
        _ transport: FakeTransport, clock: TestClock = TestClock(), requireCrossSigned: Bool = true
    ) -> RTCPerMemberEncryption {
        RTCPerMemberEncryption(
            transport: transport, roomId: Self.room, ownSender: Self.me,
            ownMemberId: Self.ownMemberId, requireCrossSigned: requireCrossSigned,
            sleep: { _ in throw CancellationError() }, now: { clock.now })
    }

    private func transport(_ ids: [String]) async -> FakeTransport {
        let transport = FakeTransport()
        for id in ids { await transport.setDevice(id, Self.device(id)) }
        return transport
    }

    private func collect(_ stream: AsyncStream<RTCKeyEvent>) async -> [RTCKeyEvent] {
        var events: [RTCKeyEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    private func ownIndices(_ events: [RTCKeyEvent]) -> [Int] {
        events.compactMap { if case .ownKeyActivated(let key) = $0 { key.index } else { nil } }
    }

    // MARK: - Wire format

    struct WireCase: Sendable, CustomTestStringConvertible {
        var name: String
        var content: [String: AnyCodable]
        var valid: Bool
        var testDescription: String { name }
    }

    static func content(index: AnyCodable = .int(3), key: String? = nil, memberId: String = "m1")
        -> [String: AnyCodable]
    {
        let raw = key ?? Data(repeating: 7, count: 32).base64EncodedString()
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return [
            "room_id": .string(room.value), "member_id": .string(memberId),
            "media_key": .object(["index": index, "key": .string(raw)]),
        ]
    }

    static let wireCases: [WireCase] = [
        WireCase(name: "valid 32-byte key", content: content(), valid: true),
        WireCase(name: "index 255", content: content(index: .int(255)), valid: true),
        WireCase(name: "index 256", content: content(index: .int(256)), valid: false),
        WireCase(name: "negative index", content: content(index: .int(-1)), valid: false),
        WireCase(name: "string index", content: content(index: .string("3")), valid: false),
        WireCase(
            name: "16-byte key (reference implementation)",
            content: content(key: Data(repeating: 7, count: 16).base64EncodedString()
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))),
            valid: false),
        WireCase(
            name: "padded base64",
            content: content(key: Data(repeating: 7, count: 32).base64EncodedString()),
            valid: false),
        WireCase(name: "empty member ID", content: content(memberId: ""), valid: false),
    ]

    @Test("Key content is validated", arguments: wireCases)
    func wire(_ c: WireCase) throws {
        let key = RTCEncryptionKey(content: c.content)
        #expect((key != nil) == c.valid)
        if let key { #expect(RTCEncryptionKey(content: key.content) == key) }
    }

    // MARK: - Outbound rotation

    @Test("Start activates key 0 and shares 32-byte keys with others only")
    func start() async throws {
        let transport = await transport(["a", "b"])
        let subject = manager(transport)
        let events = await subject.events()
        await subject.start(members: [Self.member("a"), Self.member("b"), Self.member(Self.ownMemberId)])
        #expect(Set(await transport.sent) == [.init(to: "a", index: 0), .init(to: "b", index: 0)])
        #expect(await transport.keyLengths == [32])
        await subject.stop()
        #expect(ownIndices(await collect(events)) == [0])
    }

    @Test("A leave rotates for the remaining members, activating after the delay")
    func leaveRotates() async throws {
        let transport = await transport(["a", "b"])
        let subject = manager(transport)
        let events = await subject.events()
        await subject.start(members: [Self.member("a"), Self.member("b")])
        await transport.clear()
        await subject.membersChanged([Self.member("a")])
        #expect(await transport.sent == [.init(to: "a", index: 1)])
        #expect(await subject.activeIndex == 0)
        #expect(await subject.pendingIndex == 1)
        await subject.activatePendingKey()
        #expect(await subject.activeIndex == 1)
        await subject.stop()
        #expect(ownIndices(await collect(events)) == [0, 1])
    }

    @Test("A join inside the grace period gets the current key, after it a rotation", arguments: [
        (5.0, false), (11.0, true),
    ])
    func joinGrace(_ elapsed: TimeInterval, _ rotates: Bool) async throws {
        let transport = await transport(["a", "b"])
        let clock = TestClock()
        let subject = manager(transport, clock: clock)
        await subject.start(members: [Self.member("a")])
        await transport.clear()
        clock.advance(by: elapsed)
        await subject.membersChanged([Self.member("a"), Self.member("b")])
        if rotates {
            #expect(Set(await transport.sent) == [.init(to: "a", index: 1), .init(to: "b", index: 1)])
        } else {
            #expect(await transport.sent == [.init(to: "b", index: 0)])
            #expect(await subject.pendingIndex == nil)
        }
    }

    @Test("Leaves during the activation delay coalesce into one more rotation")
    func coalescing() async throws {
        let transport = await transport(["a", "b", "c", "d"])
        let subject = manager(transport)
        await subject.start(members: ["a", "b", "c"].map(Self.member))
        await subject.membersChanged(["b", "c"].map(Self.member))  // a leaves: key 1 pending
        await transport.clear()
        await subject.membersChanged(["c", "d"].map(Self.member))  // b leaves, d joins
        // No new rotation yet; the joiner gets the pending key.
        #expect(await transport.sent == [.init(to: "d", index: 1)])
        #expect(await subject.pendingIndex == 1)
        await transport.clear()
        await subject.activatePendingKey()
        #expect(await subject.activeIndex == 1)
        #expect(await subject.pendingIndex == 2)
        #expect(Set(await transport.sent) == [.init(to: "c", index: 2), .init(to: "d", index: 2)])
    }

    @Test("Periodic rotation advances the key, waits while one is pending, and wraps at 255")
    func periodicAndWrap() async throws {
        let transport = await transport(["a"])
        let subject = manager(transport)
        await subject.start(members: [Self.member("a")])
        await subject.periodicRotate()
        #expect(await subject.pendingIndex == 1)
        await subject.periodicRotate()
        #expect(await subject.pendingIndex == 1)
        await subject.activatePendingKey()
        for _ in 0..<255 {
            await subject.periodicRotate()
            await subject.activatePendingKey()
        }
        #expect(await subject.activeIndex == 0)
    }

    @Test("Keys go only to known, cross-signed devices")
    func recipients() async throws {
        let transport = FakeTransport()
        await transport.setDevice("signed", Self.device("signed"))
        await transport.setDevice("unsigned", Self.device("unsigned", crossSigned: false))
        let subject = manager(transport)
        await subject.start(members: ["signed", "unsigned", "unknown"].map(Self.member))
        #expect(await transport.sent == [.init(to: "signed", index: 0)])
    }

    @Test("Failed deliveries are retried without blocking others")
    func retry() async throws {
        let transport = await transport(["a", "b"])
        await transport.setFailing(["b"])
        let subject = manager(transport)
        await subject.start(members: [Self.member("a"), Self.member("b")])
        #expect(await transport.sent == [.init(to: "a", index: 0)])
        #expect(await subject.retryUndelivered())
        await transport.setFailing([])
        #expect(await !subject.retryUndelivered())
        #expect(await transport.sent.last == .init(to: "b", index: 0))
    }

    // MARK: - Inbound

    static func keyEvent(
        from id: String, memberId: String? = nil, room: RoomId = room,
        origin: OlmOrigin? = OlmOrigin(curve25519: "C-a", ed25519: "E-a"),
        sender: String? = nil
    ) -> BasicEvent {
        var event = BasicEvent(
            type: RTCIdentifier.encryptionKeyEventType,
            sender: UserId(unchecked: sender ?? "@\(id):test"),
            content: RTCEncryptionKey(
                roomId: room, memberId: memberId ?? id, index: 4,
                key: Data(repeating: 9, count: 32)).content)
        event.olmOrigin = origin
        return event
    }

    struct InboundCase: Sendable, CustomTestStringConvertible {
        var name: String
        var event: BasicEvent
        var crossSigned: Bool
        var accepted: Bool
        var testDescription: String { name }
    }

    static let inboundCases: [InboundCase] = [
        InboundCase(name: "valid key", event: keyEvent(from: "a"), crossSigned: true, accepted: true),
        InboundCase(
            name: "sent in cleartext", event: keyEvent(from: "a", origin: nil),
            crossSigned: true, accepted: false),
        InboundCase(
            name: "for another room",
            event: keyEvent(from: "a", room: RoomId(unchecked: "!other:test")),
            crossSigned: true, accepted: false),
        InboundCase(
            name: "sender differs from the member's", event: keyEvent(from: "a", sender: "@mallory:test"),
            crossSigned: true, accepted: false),
        InboundCase(
            name: "device differs from the membership's",
            event: keyEvent(from: "a", origin: OlmOrigin(curve25519: "C-other", ed25519: "E-a")),
            crossSigned: true, accepted: false),
        InboundCase(
            name: "device not cross-signed", event: keyEvent(from: "a"),
            crossSigned: false, accepted: false),
        InboundCase(
            name: "claims our own member ID", event: keyEvent(from: "a", memberId: ownMemberId),
            crossSigned: true, accepted: false),
    ]

    @Test("Inbound keys need Olm, the member's sender and device, and cross-signing",
          arguments: inboundCases)
    func inbound(_ c: InboundCase) async throws {
        let transport = FakeTransport()
        await transport.setDevice("a", Self.device("a", crossSigned: c.crossSigned))
        let subject = manager(transport)
        let events = await subject.events()
        await subject.start(members: [Self.member("a")])
        await subject.ingest(c.event)
        await subject.stop()
        let remote = await collect(events).compactMap {
            if case .remoteKey(let key) = $0 { key } else { nil }
        }
        #expect(remote.count == (c.accepted ? 1 : 0))
        if let key = remote.first {
            #expect(key.identity == LiveKitTransportRules.participantIdentity(
                sender: UserId(unchecked: "@a:test"), memberId: "a"))
            #expect(key.index == 4)
        }
    }

    @Test("Keys arriving before the membership are held, then applied or expired")
    func heldKeys() async throws {
        let transport = await transport(["a", "b"])
        let clock = TestClock()
        let subject = manager(transport, clock: clock)
        let events = await subject.events()
        await subject.start(members: [])
        await subject.ingest(Self.keyEvent(from: "a"))
        var expired = Self.keyEvent(from: "b", origin: OlmOrigin(curve25519: "C-b", ed25519: "E-b"))
        expired.sender = UserId(unchecked: "@b:test")
        await subject.ingest(expired)
        clock.advance(by: 301)
        // A later ingest prunes b's stale key; a's member arrives in time.
        await subject.ingest(Self.keyEvent(from: "a"))
        await subject.membersChanged([Self.member("a"), Self.member("b")])
        await subject.stop()
        let remote = await collect(events).compactMap {
            if case .remoteKey(let key) = $0 { key.memberId } else { nil }
        }
        #expect(remote == ["a"])
    }
}
