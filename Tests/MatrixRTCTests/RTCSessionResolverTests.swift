import Foundation
import Testing
import MatrixKit
@testable import MatrixRTC

/// MSC4143 joined-member resolution: one case per MUST condition.
@Suite("RTCSessionResolver")
struct RTCSessionResolverTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let room = RoomId(unchecked: "!room:x")
    static let alice = UserId(unchecked: "@alice:x")
    static let info = EventEncryptionInfo(
        sessionId: "s", senderCurve25519: "C", senderEd25519: "E", isForwarded: false)

    static func slot(open: Bool = true, app: String = "m.call", encrypted: Bool = true)
        -> [String: [String: AnyCodable]]
    {
        var content: [String: AnyCodable] = [
            "status": .string(open ? "open" : "closed"),
            "application": .object(["type": .string(app)]),
        ]
        if encrypted { content["encryption"] = .object(["type": .string("m.per_member")]) }
        return [CallApplication.slotId: content]
    }

    static func entry(
        sender: UserId = alice, memberId: String = "m1", slotId: String = CallApplication.slotId,
        membership: String = "join", app: String = "m.call", type: String = "m.rtc.member",
        encrypted: Bool = true, expiresIn: TimeInterval = 600
    ) -> StickyMapEntry {
        var content: [String: AnyCodable] = [
            "slot_id": .string(slotId),
            "member": .object(["id": .string(memberId), "membership": .string(membership)]),
            "msc4354_sticky_key": .string(memberId),
        ]
        if membership == "join" { content["application"] = .object(["type": .string(app)]) }
        let event = MessageEvent(
            type: type, eventId: EventId(unchecked: "$\(memberId)"), sender: sender,
            originServerTs: 1, content: content,
            encryptionInfo: encrypted ? info : nil)
        return StickyMapEntry(
            key: StickyMapKey(roomId: room, sender: sender, type: type, stickyKey: memberId),
            event: event, expiresAt: now.addingTimeInterval(expiresIn))
    }

    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var slots: [String: [String: AnyCodable]]
        var entries: [StickyMapEntry]
        var membership: Membership?
        var roomEncrypted: Bool
        var joinable: Bool
        var joined: [String]
        var unknown: Bool
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        Case(
            name: "valid encrypted join", slots: slot(), entries: [entry()],
            membership: .join, roomEncrypted: true, joinable: true, joined: ["m1"], unknown: false),
        Case(
            name: "no slot event", slots: [:], entries: [entry()],
            membership: .join, roomEncrypted: true, joinable: false, joined: [], unknown: false),
        Case(
            name: "closed slot", slots: slot(open: false), entries: [entry()],
            membership: .join, roomEncrypted: true, joinable: false, joined: [], unknown: false),
        Case(
            name: "member application differs from the slot's",
            slots: slot(), entries: [entry(app: "m.other")],
            membership: .join, roomEncrypted: true, joinable: true, joined: [], unknown: false),
        Case(
            name: "member of another slot",
            slots: slot(), entries: [entry(slotId: "m.call#other")],
            membership: .join, roomEncrypted: true, joinable: true, joined: [], unknown: false),
        Case(
            name: "leaving membership", slots: slot(), entries: [entry(membership: "leave")],
            membership: .join, roomEncrypted: true, joinable: true, joined: [], unknown: false),
        Case(
            name: "no longer sticky", slots: slot(), entries: [entry(expiresIn: -1)],
            membership: .join, roomEncrypted: true, joinable: true, joined: [], unknown: false),
        Case(
            name: "plaintext membership in an encrypted room",
            slots: slot(), entries: [entry(encrypted: false)],
            membership: .join, roomEncrypted: true, joinable: true, joined: [], unknown: false),
        Case(
            name: "encrypted room with an unencrypted slot",
            slots: slot(encrypted: false), entries: [entry()],
            membership: .join, roomEncrypted: true, joinable: false, joined: [], unknown: false),
        Case(
            name: "unencrypted room, unencrypted slot and membership",
            slots: slot(encrypted: false), entries: [entry(encrypted: false)],
            membership: .join, roomEncrypted: false, joinable: true, joined: ["m1"], unknown: false),
        Case(
            name: "encrypted membership in an unencrypted room",
            slots: slot(encrypted: false), entries: [entry()],
            membership: .join, roomEncrypted: false, joinable: true, joined: [], unknown: false),
        Case(
            name: "encrypted room with a slot of unknown encryption",
            slots: [CallApplication.slotId: [
                "status": .string("open"),
                "application": .object(["type": .string("m.call")]),
                "encryption": .object(["type": .string("org.example.other")]),
            ]],
            entries: [entry()],
            membership: .join, roomEncrypted: true, joinable: false, joined: [], unknown: false),
        Case(
            name: "unencrypted room with an encrypted slot",
            slots: slot(), entries: [entry(encrypted: false)],
            membership: .join, roomEncrypted: false, joinable: false, joined: [], unknown: false),
        Case(
            name: "sender left the room", slots: slot(), entries: [entry()],
            membership: .leave, roomEncrypted: true, joinable: true, joined: [], unknown: false),
        Case(
            name: "sender membership unknown locally", slots: slot(), entries: [entry()],
            membership: nil, roomEncrypted: true, joinable: true, joined: [], unknown: true),
        Case(
            name: "other event types in the map are ignored",
            slots: slot(), entries: [entry(type: "m.other")],
            membership: .join, roomEncrypted: true, joinable: true, joined: [], unknown: false),
    ]

    @Test("Joined members satisfy every MSC4143 condition", arguments: cases)
    func resolve(_ c: Case) {
        let state = RTCSessionResolver.resolve(
            slotId: CallApplication.slotId, slotContents: c.slots, memberEntries: c.entries,
            membership: { _ in c.membership }, roomIsEncrypted: c.roomEncrypted, now: Self.now)
        #expect(state.isJoinable == c.joinable)
        #expect(state.members.map(\.member.memberId) == c.joined)
        #expect(state.isActive == !c.joined.isEmpty)
        #expect(state.unknownMembershipSenders == (c.unknown ? [Self.alice] : []))
    }

    @Test("Reopening a slot revives lingering joins, as MSC4143 warns")
    func lingeringJoin() {
        let entries = [Self.entry()]
        let closed = RTCSessionResolver.resolve(
            slotId: CallApplication.slotId, slotContents: Self.slot(open: false),
            memberEntries: entries, membership: { _ in .join }, roomIsEncrypted: true,
            now: Self.now)
        let reopened = RTCSessionResolver.resolve(
            slotId: CallApplication.slotId, slotContents: Self.slot(),
            memberEntries: entries, membership: { _ in .join }, roomIsEncrypted: true,
            now: Self.now)
        #expect(!closed.isActive)
        #expect(reopened.members.map(\.member.memberId) == ["m1"])
    }

    @Test("Members are sorted and the next expiry is the earliest")
    func orderingAndExpiry() {
        let bob = UserId(unchecked: "@bob:x")
        let state = RTCSessionResolver.resolve(
            slotId: CallApplication.slotId, slotContents: Self.slot(),
            memberEntries: [
                Self.entry(sender: bob, memberId: "b1", expiresIn: 900),
                Self.entry(memberId: "a2", expiresIn: 300),
                Self.entry(memberId: "a1", expiresIn: 600),
            ],
            membership: { _ in .join }, roomIsEncrypted: true, now: Self.now)
        #expect(state.members.map(\.member.memberId) == ["a1", "a2", "b1"])
        #expect(state.nextExpiry == Self.now.addingTimeInterval(300))
        #expect(state.members.first?.encryptionInfo == Self.info)
    }
}
