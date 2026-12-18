import Foundation
import Testing
import MatrixKit
@testable import MatrixRTC

/// MSC4075 invites and declines: content parsing in both the current and
/// the reference implementation's shapes, and receiving-side activeness.
@Suite("RTCRinging")
struct RTCRingingTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let nowMs = 1_700_000_000_000
    static let room = RoomId(unchecked: "!room:x")
    static let me = UserId(unchecked: "@me:x")
    static let alice = UserId(unchecked: "@alice:x")
    static let slotId = CallApplication.slotId

    static func inviteContent(
        slotId: String? = slotId, senderTs: Int = nowMs - 10_000, lifetime: Int = 90_000,
        users: [UserId]? = [me], room: Bool? = nil
    ) -> [String: AnyCodable] {
        var mentions: [String: AnyCodable] = [:]
        if let users { mentions["user_ids"] = .array(users.map { .string($0.value) }) }
        if let room { mentions["room"] = .bool(room) }
        var content: [String: AnyCodable] = [
            "sender_ts": .int(senderTs), "lifetime": .int(lifetime), "m.mentions": .object(mentions),
        ]
        if let slotId {
            content["slot_id"] = .string(slotId)
            content["msc4354_sticky_key"] = .string(slotId)
        }
        return content
    }

    static func event(
        _ type: String, id: String, sender: UserId = alice, originTs: Int = nowMs - 10_000,
        content: [String: AnyCodable], sticky: Bool = true
    ) -> MessageEvent {
        MessageEvent(
            type: type, eventId: EventId(unchecked: id), sender: sender, roomId: room,
            originServerTs: originTs, content: content,
            sticky: sticky ? StickyInfo(durationMs: 3_600_000) : nil)
    }

    static func entry(_ event: MessageEvent, stickyKey: String, expiresIn: TimeInterval = 600) -> StickyMapEntry {
        StickyMapEntry(
            key: StickyMapKey(roomId: room, sender: event.sender, type: event.type, stickyKey: stickyKey),
            event: event, expiresAt: now.addingTimeInterval(expiresIn))
    }

    static func invite(
        id: String = "$invite", sender: UserId = alice, originTs: Int = nowMs - 10_000,
        content: [String: AnyCodable] = inviteContent()
    ) -> StickyMapEntry {
        entry(
            event(RTCRinging.inviteEventType, id: id, sender: sender, originTs: originTs, content: content),
            stickyKey: slotId)
    }

    static func member(
        _ sender: UserId, id: String, membership: String = "join", originTs: Int = nowMs
    ) -> StickyMapEntry {
        var content: [String: AnyCodable] = [
            "slot_id": .string(slotId),
            "member": .object(["id": .string(id), "membership": .string(membership)]),
            "msc4354_sticky_key": .string(id),
        ]
        if membership == "join" { content["application"] = .object(["type": .string("m.call")]) }
        return entry(
            event(RTCIdentifier.memberEventType, id: "$\(id)", sender: sender, originTs: originTs, content: content),
            stickyKey: id)
    }

    static let openSlot: [String: [String: AnyCodable]] = [
        slotId: CallApplication.openSlot(encryptedRoom: false).content,
    ]

    static func active(
        invites: [StickyMapEntry] = [invite()], unsticky: [MessageEvent] = [],
        members: [StickyMapEntry] = [], declines: [MessageEvent] = [],
        slots: [String: [String: AnyCodable]] = openSlot, canNotifyRoom: Bool = false
    ) -> [RTCActiveInvite] {
        RTCInviteResolver.activeInvites(
            for: me, inviteEntries: invites, unstickyInvites: unsticky, memberEntries: members,
            declines: declines, slotContents: slots, canNotifyRoom: { _ in canNotifyRoom }, now: now)
    }

    // MARK: - Content

    @Test func currentShapeRoundTrips() throws {
        let invite = RTCInvite(
            slotId: Self.slotId, senderTimestamp: 42, mentionedUsers: [Self.me], legacyIntent: .video)
        let parsed = try #require(RTCInvite(content: invite.content))
        #expect(parsed == invite)
        #expect(invite.content["msc4354_sticky_key"] == .string(Self.slotId))
        #expect(invite.content["notification_type"] == .string("ring"))
    }

    @Test func referenceImplementationShapeIsAccepted() throws {
        var content = Self.inviteContent(slotId: nil)
        content["m.relates_to"] = .object([
            "rel_type": .string("m.reference"), "event_id": .string("$membership"),
        ])
        content["notification_type"] = .string("ring")
        content["m.call.intent"] = .string("m.audio")
        let invite = try #require(RTCInvite(content: content))
        #expect(invite.slot == .membershipEvent(EventId(unchecked: "$membership")))
        #expect(invite.legacyIntent == .audio)
    }

    static let malformed: [(String, [String: AnyCodable])] = [
        ("withdrawal", RTCInvite.withdrawalContent(slotId: slotId)),
        ("no target", inviteContent(users: nil)),
        ("empty users, no room", inviteContent(users: [])),
        ("negative lifetime", inviteContent(lifetime: -1)),
        ("no slot or reference", inviteContent(slotId: nil)),
        ("sticky key differs from slot", {
            var content = inviteContent()
            content["msc4354_sticky_key"] = .string("other")
            return content
        }()),
        ("non-string user ID", {
            var content = inviteContent()
            content["m.mentions"] = .object(["user_ids": .array([.int(1)])])
            return content
        }()),
    ]

    @Test(arguments: malformed)
    func malformedContentIsRejected(name: String, content: [String: AnyCodable]) {
        #expect(RTCInvite(content: content) == nil, "\(name)")
    }

    @Test func withdrawalIsRecognised() {
        #expect(RTCInvite.isWithdrawal(RTCInvite.withdrawalContent(slotId: Self.slotId)))
        #expect(!RTCInvite.isWithdrawal(Self.inviteContent()))
    }

    @Test func lifetimeIsCapped() throws {
        let invite = try #require(RTCInvite(content: Self.inviteContent(lifetime: 600_000)))
        #expect(invite.lifetimeMs == RTCRinging.maxLifetimeMs)
    }

    @Test func expiryUsesServerTimeWhenTheSenderClockRunsAhead() throws {
        let origin = Self.nowMs - 10_000
        let onTime = try #require(RTCInvite(content: Self.inviteContent(senderTs: origin + 5_000)))
        #expect(onTime.expiry(originServerTs: origin, now: Self.now)
            == Date(timeIntervalSince1970: Double(origin + 5_000 + 90_000) / 1000))
        let ahead = try #require(RTCInvite(content: Self.inviteContent(senderTs: origin + 60_000)))
        #expect(ahead.expiry(originServerTs: origin, now: Self.now)
            == Date(timeIntervalSince1970: Double(origin + 90_000) / 1000))
    }

    @Test func declineRoundTrips() {
        let invite = EventId(unchecked: "$invite")
        #expect(RTCDecline.declinedInvite(in: RTCDecline.content(declining: invite)) == invite)
        var mismatched = RTCDecline.content(declining: invite)
        mismatched["msc4354_sticky_key"] = .string("$other")
        #expect(RTCDecline.declinedInvite(in: mismatched) == nil)
    }

    // MARK: - Activeness

    @Test func anInviteForTheUserIsActive() throws {
        let invite = try #require(Self.active().first)
        #expect(invite.eventId == EventId(unchecked: "$invite"))
        #expect(invite.sender == Self.alice)
        #expect(invite.slotId == Self.slotId)
    }

    static let inactiveCases: [(String, [RTCActiveInvite])] = [
        ("sent by the user", active(invites: [invite(sender: me)])),
        ("withdrawn", active(invites: [invite(content: RTCInvite.withdrawalContent(slotId: slotId))])),
        ("slot closed", active(slots: [slotId: ["status": .string("closed")]])),
        ("no slot", active(slots: [:])),
        ("lifetime over", active(invites: [invite(content: inviteContent(senderTs: nowMs - 100_000))])),
        ("someone else mentioned", active(invites: [invite(content: inviteContent(users: [alice]))])),
        ("room mention without permission",
         active(invites: [invite(content: inviteContent(users: nil, room: true))])),
        ("declined", active(declines: [
            event(RTCRinging.declineEventType, id: "$decline", sender: me,
                  content: RTCDecline.content(declining: EventId(unchecked: "$invite"))),
        ])),
        ("already joined", active(members: [member(me, id: "mine")])),
        ("left after the invite", active(members: [member(me, id: "mine", membership: "leave")])),
    ]

    @Test(arguments: inactiveCases)
    func inactiveInvitesDontRing(name: String, result: [RTCActiveInvite]) {
        #expect(result.isEmpty, "\(name)")
    }

    @Test func roomMentionRingsWhenTheSenderMayNotifyTheRoom() {
        let invites = [Self.invite(content: Self.inviteContent(users: nil, room: true))]
        #expect(Self.active(invites: invites, canNotifyRoom: true).count == 1)
    }

    @Test func leavingBeforeTheInviteDoesntCountAsActing() {
        let earlierLeave = Self.member(
            Self.me, id: "mine", membership: "leave", originTs: Self.nowMs - 60_000)
        #expect(Self.active(members: [earlierLeave]).count == 1)
    }

    @Test func someoneElsesDeclineDoesntCount() {
        let decline = Self.event(
            RTCRinging.declineEventType, id: "$decline", sender: Self.alice,
            content: RTCDecline.content(declining: EventId(unchecked: "$invite")))
        #expect(Self.active(declines: [decline]).count == 1)
    }

    @Test func olderInvitesFindTheirSlotThroughTheCallersMembership() {
        let callerMember = Self.member(Self.alice, id: "theirs")
        var content = Self.inviteContent(slotId: nil)
        content["m.relates_to"] = .object([
            "rel_type": .string("m.reference"), "event_id": .string("$theirs"),
        ])
        let result = Self.active(invites: [Self.invite(content: content)], members: [callerMember])
        #expect(result.first?.slotId == Self.slotId)
    }

    @Test func unstickyInvitesCountButStickyOnesOnlyFromTheMap() {
        let unsticky = Self.event(
            RTCRinging.inviteEventType, id: "$plain", content: Self.inviteContent(), sticky: false)
        let stickyDuplicate = Self.event(
            RTCRinging.inviteEventType, id: "$dup", content: Self.inviteContent())
        let result = Self.active(invites: [], unsticky: [unsticky, stickyDuplicate])
        #expect(result.map(\.eventId) == [EventId(unchecked: "$plain")])
    }

    // MARK: - Permissions

    @Test func roomNotificationsNeedTheirPowerLevel() {
        let levels: [String: AnyCodable] = [
            "users": .object(["@alice:x": .int(50)]),
            "notifications": .object(["room": .int(75)]),
        ]
        #expect(!RTCPermissions.canNotifyRoom(
            Self.alice, powerLevels: levels, createSender: nil, createContent: nil))
        var defaults = levels
        defaults["notifications"] = nil
        #expect(RTCPermissions.canNotifyRoom(
            Self.alice, powerLevels: defaults, createSender: nil, createContent: nil))
    }
}
