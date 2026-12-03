import Foundation
import MatrixKit

/// Identifiers and limits for MatrixRTC invites ("ringing") and declines
/// (MSC4075, which absorbed MSC4310).
///
/// MSC4075 is unmerged, so the event types are its unstable names. The
/// invite type keeps `rtc.notification` from an earlier draft that was
/// implemented first. Switch to `m.rtc.invite` / `m.rtc.decline` once a
/// spec version includes them.
public enum RTCRinging {
    /// Invite event type (stable: `m.rtc.invite`).
    public static let inviteEventType = "org.matrix.msc4075.rtc.notification"
    /// Decline event type (stable: `m.rtc.decline`).
    public static let declineEventType = "org.matrix.msc4310.rtc.decline"
    /// The longest an invite stays active, whatever its `lifetime` says.
    public static let maxLifetimeMs = 120_000
    /// The lifetime MSC4075 recommends for new invites.
    public static let defaultLifetimeMs = 90_000
    /// How far `sender_ts` may run ahead of `origin_server_ts` before the
    /// lifetime is measured from the server's timestamp instead (matches
    /// the reference implementation).
    public static let maxSenderClockAheadMs = 20_000
}

/// The content of an invite: who to ring, for which slot, and for how long.
public struct RTCInvite: Hashable, Sendable {
    /// Where the invite points. Current invites name the slot; invites
    /// from before `slot_id` existed reference the sender's membership.
    public enum SlotReference: Hashable, Sendable {
        case slot(String)
        case membershipEvent(EventId)
    }

    public var slot: SlotReference
    /// When the sending client created the invite, in ms since the epoch.
    public var senderTimestamp: Int
    /// How long the invite is active, in ms, capped at
    /// ``RTCRinging/maxLifetimeMs``.
    public var lifetimeMs: Int
    /// Users the invite targets.
    public var mentionedUsers: [UserId]
    /// Whether the invite targets the whole room.
    public var mentionsRoom: Bool
    /// The caller's media, sent as `m.call.intent` by the reference
    /// implementation. MSC4075 dropped it in favour of the caller's
    /// membership, so it's only a fallback.
    public var legacyIntent: CallApplication.Intent?

    public init(
        slotId: String, senderTimestamp: Int, lifetimeMs: Int = RTCRinging.defaultLifetimeMs,
        mentionedUsers: [UserId] = [], mentionsRoom: Bool = false,
        legacyIntent: CallApplication.Intent? = nil
    ) {
        self.slot = .slot(slotId)
        self.senderTimestamp = senderTimestamp
        self.lifetimeMs = min(lifetimeMs, RTCRinging.maxLifetimeMs)
        self.mentionedUsers = mentionedUsers
        self.mentionsRoom = mentionsRoom
        self.legacyIntent = legacyIntent
    }

    /// The slot ID, when the invite names it.
    public var slotId: String? {
        if case .slot(let id) = slot { id } else { nil }
    }

    /// Parse invite content. Nil for a withdrawal (see ``isWithdrawal(_:)``),
    /// or when required fields are missing or malformed, the sticky key
    /// doesn't match the slot, or nobody is targeted.
    public init?(content: [String: AnyCodable]) {
        guard !Self.isWithdrawal(content) else { return nil }
        if let slotId = content["slot_id"] {
            guard let slotId = slotId.stringValue, !slotId.isEmpty else { return nil }
            slot = .slot(slotId)
        } else if
            let relation = content["m.relates_to"]?.objectValue,
            relation["rel_type"]?.stringValue == RelationType.reference.rawValue,
            let eventId = relation["event_id"]?.stringValue
        {
            slot = .membershipEvent(EventId(unchecked: eventId))
        } else {
            return nil
        }
        // A sticky key is checked only when present: invites sent without
        // stickiness can still be valid.
        if let stickyKey = content[StickyEvents.contentKey] {
            guard case .slot(let slotId) = slot, stickyKey.stringValue == slotId else { return nil }
        }
        guard
            let senderTimestamp = content["sender_ts"]?.intValue, senderTimestamp >= 0,
            let lifetime = content["lifetime"]?.intValue, lifetime >= 0,
            let mentions = content["m.mentions"]?.objectValue
        else { return nil }
        var users: [UserId] = []
        if let userIds = mentions["user_ids"] {
            guard let values = userIds.arrayValue else { return nil }
            let strings = values.compactMap(\.stringValue)
            guard strings.count == values.count else { return nil }
            users = strings.map(UserId.init(unchecked:))
        }
        var room = false
        if let roomValue = mentions["room"] {
            guard let flag = roomValue.boolValue else { return nil }
            room = flag
        }
        guard room || !users.isEmpty else { return nil }
        self.senderTimestamp = senderTimestamp
        self.lifetimeMs = min(lifetime, RTCRinging.maxLifetimeMs)
        self.mentionedUsers = users
        self.mentionsRoom = room
        self.legacyIntent = content["m.call.intent"]?.stringValue.flatMap(CallApplication.Intent.init)
    }

    /// Whether `content` withdraws an earlier invite: empty apart from the
    /// sticky key.
    public static func isWithdrawal(_ content: [String: AnyCodable]) -> Bool {
        content.keys.allSatisfy { $0 == StickyEvents.contentKey }
    }

    /// Content that withdraws the sender's invite for `slotId`.
    public static func withdrawalContent(slotId: String) -> [String: AnyCodable] {
        [StickyEvents.contentKey: .string(slotId)]
    }

    /// When the invite stops being active, given the event's
    /// `origin_server_ts`. The lifetime counts from `sender_ts` unless
    /// that runs more than ``RTCRinging/maxSenderClockAheadMs`` ahead of
    /// the server, and never extends more than
    /// ``RTCRinging/maxLifetimeMs`` past `now`.
    public func expiry(originServerTs: Int, now: Date) -> Date {
        let basis = senderTimestamp - originServerTs > RTCRinging.maxSenderClockAheadMs
            ? originServerTs : senderTimestamp
        let nowMs = Int(now.timeIntervalSince1970 * 1000)
        let expiryMs = min(basis + lifetimeMs, nowMs + RTCRinging.maxLifetimeMs)
        return Date(timeIntervalSince1970: Double(expiryMs) / 1000)
    }

    /// Invite content to send. `slot` must be ``SlotReference/slot(_:)``.
    /// Also carries the fields older reference-implementation clients
    /// read (`notification_type`, `m.call.intent`).
    public var content: [String: AnyCodable] {
        var mentions: [String: AnyCodable] = [:]
        if !mentionedUsers.isEmpty {
            mentions["user_ids"] = .array(mentionedUsers.map { .string($0.value) })
        }
        if mentionsRoom { mentions["room"] = .bool(true) }
        var content: [String: AnyCodable] = [
            "sender_ts": .int(senderTimestamp),
            "lifetime": .int(lifetimeMs),
            "m.mentions": .object(mentions),
            "notification_type": .string(mentionsRoom ? "notification" : "ring"),
        ]
        if let slotId {
            content["slot_id"] = .string(slotId)
            content[StickyEvents.contentKey] = .string(slotId)
        }
        if let legacyIntent { content["m.call.intent"] = .string(legacyIntent.rawValue) }
        return content
    }
}

/// A decline of one invite.
public enum RTCDecline {
    /// Decline content for `inviteEventId`: a reference relation to the
    /// invite, keyed on it in the sticky map.
    public static func content(declining inviteEventId: EventId) -> [String: AnyCodable] {
        [
            "m.relates_to": .object([
                "rel_type": .string(RelationType.reference.rawValue),
                "event_id": .string(inviteEventId.value),
            ]),
            StickyEvents.contentKey: .string(inviteEventId.value),
        ]
    }

    /// The invite that decline `content` declines, or nil when malformed.
    public static func declinedInvite(in content: [String: AnyCodable]) -> EventId? {
        guard
            let relation = content["m.relates_to"]?.objectValue,
            relation["rel_type"]?.stringValue == RelationType.reference.rawValue,
            let eventId = relation["event_id"]?.stringValue
        else { return nil }
        if let stickyKey = content[StickyEvents.contentKey], stickyKey.stringValue != eventId {
            return nil
        }
        return EventId(unchecked: eventId)
    }
}

extension RTCPermissions {
    /// Whether `user` may trigger room-wide notifications (`@room`), which
    /// a room-targeted invite needs to ring anyone.
    public static func canNotifyRoom(
        _ user: UserId, powerLevels: [String: AnyCodable]?,
        createSender: UserId?, createContent: [String: AnyCodable]?
    ) -> Bool {
        let threshold = powerLevels?["notifications"]?.objectValue?["room"]?.intValue ?? 50
        return level(of: user, powerLevels, createSender, createContent) >= threshold
    }
}

/// An invite that should ring the user now.
public struct RTCActiveInvite: Hashable, Sendable {
    public var eventId: EventId
    public var sender: UserId
    public var slotId: String
    public var invite: RTCInvite
    /// When the invite stops being active on its own.
    public var expiresAt: Date
}

/// Which invites in a room should ring the user (MSC4075 "Invite
/// activeness", receiving side).
public enum RTCInviteResolver {
    /// Invites that are active for `userId` at `now`. An invite is active
    /// when all of these hold:
    /// - it wasn't sent by the user, and isn't a withdrawal;
    /// - if sticky, it is the sender's current entry for its slot;
    /// - its slot exists and is open;
    /// - its lifetime hasn't run out;
    /// - it mentions the user, or the room when the sender may notify it;
    /// - the user hasn't joined the slot, or left it since the invite;
    /// - the user hasn't declined it.
    ///
    /// - Parameters:
    ///   - inviteEntries: the room's sticky map for the invite type.
    ///   - unstickyInvites: invites delivered without stickiness (seen in
    ///     the timeline), which can't be superseded or withdrawn.
    ///   - memberEntries: the room's `m.rtc.member` sticky map.
    ///   - declines: decline events, from the sticky map or the timeline.
    ///   - slotContents: `m.rtc.slot` state content by slot ID.
    ///   - canNotifyRoom: whether a sender may notify the whole room.
    /// - Returns: active invites, soonest to expire first.
    public static func activeInvites(
        for userId: UserId,
        inviteEntries: [StickyMapEntry],
        unstickyInvites: [MessageEvent] = [],
        memberEntries: [StickyMapEntry],
        declines: [MessageEvent],
        slotContents: [String: [String: AnyCodable]],
        canNotifyRoom: (UserId) -> Bool,
        now: Date
    ) -> [RTCActiveInvite] {
        let declined = Set(declines.compactMap { event -> EventId? in
            guard event.sender == userId else { return nil }
            return RTCDecline.declinedInvite(in: event.content)
        })
        let ownMembers = memberEntries.compactMap { entry -> (RTCMember, MessageEvent)? in
            guard
                entry.key.type == RTCIdentifier.memberEventType,
                entry.key.sender == userId,
                entry.isSticky(at: now),
                let member = RTCMember(content: entry.event.content)
            else { return nil }
            return (member, entry.event)
        }
        let candidates = inviteEntries
            .filter { $0.key.type == RTCRinging.inviteEventType && $0.isSticky(at: now) }
            .map(\.event)
            + unstickyInvites.filter { $0.type == RTCRinging.inviteEventType && $0.sticky == nil }

        var active: [RTCActiveInvite] = []
        for event in candidates {
            guard
                event.sender != userId,
                let invite = RTCInvite(content: event.content),
                let slotId = slotId(of: invite, memberEntries: memberEntries),
                slotContents[slotId].flatMap({ RTCSlot(stateKey: slotId, content: $0) })?.status == .open
            else { continue }
            let expiresAt = invite.expiry(originServerTs: event.originServerTs, now: now)
            guard expiresAt > now else { continue }
            let targeted = invite.mentionedUsers.contains(userId)
                || (invite.mentionsRoom && canNotifyRoom(event.sender))
            guard targeted, !declined.contains(event.eventId) else { continue }
            let acted = ownMembers.contains { member, memberEvent in
                guard member.slotId == slotId else { return false }
                switch member.membership {
                case .join: return true
                case .leave: return memberEvent.originServerTs >= event.originServerTs
                }
            }
            guard !acted else { continue }
            active.append(RTCActiveInvite(
                eventId: event.eventId, sender: event.sender, slotId: slotId,
                invite: invite, expiresAt: expiresAt))
        }
        return active.sorted { ($0.expiresAt, $0.eventId.value) < ($1.expiresAt, $1.eventId.value) }
    }

    /// The slot an invite is for, following an older invite's reference
    /// to the sender's membership.
    private static func slotId(of invite: RTCInvite, memberEntries: [StickyMapEntry]) -> String? {
        switch invite.slot {
        case .slot(let id):
            return id
        case .membershipEvent(let eventId):
            return memberEntries.first { $0.event.eventId == eventId }
                .flatMap { RTCMember(content: $0.event.content)?.slotId }
        }
    }
}

extension MatrixClient {
    /// Send an invite, a withdrawal, or a decline. MSC4075 requires them
    /// sticky, Megolm-encrypted in encrypted rooms, and sticky for at least
    /// the invite's lifetime; the maximum lifetime always satisfies that.
    public func sendRingingEvent(
        roomId: RoomId, type: String, content: [String: AnyCodable], encrypted: Bool
    ) async throws -> EventId {
        let stickyDurationMs = RTCRinging.maxLifetimeMs
        if encrypted {
            return try await sendEncryptedContent(
                roomId, content, eventType: type, stickyDurationMs: stickyDurationMs)
        }
        return try await messages.sendEvent(
            roomId, eventType: type, content: content, stickyDurationMs: stickyDurationMs)
    }
}
