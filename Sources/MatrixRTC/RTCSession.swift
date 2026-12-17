import Foundation
import MatrixKit

/// A member that MSC4143 considers joined to a slot.
public struct RTCJoinedMember: Hashable, Sendable {
    public var sender: UserId
    public var member: RTCMember
    public var eventId: EventId
    /// When the membership stops being sticky unless refreshed.
    public var expiresAt: Date
    /// How the membership event was encrypted; identifies the device
    /// that sent it (see `MatrixClient.senderDevice(of:in:)`). Nil only
    /// in unencrypted rooms.
    public var encryptionInfo: EventEncryptionInfo?

    public init(
        sender: UserId, member: RTCMember, eventId: EventId, expiresAt: Date,
        encryptionInfo: EventEncryptionInfo?
    ) {
        self.sender = sender
        self.member = member
        self.eventId = eventId
        self.expiresAt = expiresAt
        self.encryptionInfo = encryptionInfo
    }
}

/// The resolved state of one MatrixRTC slot at a moment in time. A
/// session exists while at least one member is joined (MSC4143).
public struct RTCSessionState: Hashable, Sendable {
    public var slotId: String
    /// The slot, when the room has an `m.rtc.slot` event for it.
    public var slot: RTCSlot?
    /// Whether members may currently join the slot.
    public var isJoinable: Bool
    /// Joined members, sorted by sender then member ID.
    public var members: [RTCJoinedMember]
    /// Senders of otherwise-joined memberships whose room membership is
    /// not known locally (e.g. lazy-loaded members). They are excluded
    /// until their membership is fetched and confirmed.
    public var unknownMembershipSenders: Set<UserId>
    /// When the earliest joined membership expires: re-resolve then,
    /// since stickiness ends without any sync activity.
    public var nextExpiry: Date?

    public init(
        slotId: String, slot: RTCSlot?, isJoinable: Bool, members: [RTCJoinedMember],
        unknownMembershipSenders: Set<UserId>, nextExpiry: Date?
    ) {
        self.slotId = slotId
        self.slot = slot
        self.isJoinable = isJoinable
        self.members = members
        self.unknownMembershipSenders = unknownMembershipSenders
        self.nextExpiry = nextExpiry
    }

    /// Whether a session is running in the slot.
    public var isActive: Bool { !members.isEmpty }
}

/// Resolves who is joined to a MatrixRTC slot from room state and the
/// `m.rtc.member` ephemeral map (MSC4143 "Joining a slot").
public enum RTCSessionResolver {
    /// A membership counts as joined only if all of these hold:
    /// - its content is a valid joining `m.rtc.member` for `slotId`;
    /// - the slot is open and joinable for the room's encryption, and
    ///   its `application.type` matches the member's;
    /// - the event is still sticky at `now`;
    /// - the event was encrypted if and only if the room is;
    /// - the sender's room membership is `join`.
    ///
    /// - Parameters:
    ///   - slotContents: `m.rtc.slot` state content by slot ID.
    ///   - memberEntries: the room's resolved `m.rtc.member` ephemeral
    ///     map (`MatrixStoreReader.stickyMap`). Other types are ignored.
    ///   - membership: the sender's current room membership, or nil when
    ///     unknown locally.
    public static func resolve(
        slotId: String,
        slotContents: [String: [String: AnyCodable]],
        memberEntries: [StickyMapEntry],
        membership: (UserId) -> Membership?,
        roomIsEncrypted: Bool,
        now: Date
    ) -> RTCSessionState {
        let slot = slotContents[slotId].flatMap { RTCSlot(stateKey: slotId, content: $0) }
        let isJoinable = slot?.isJoinable(inEncryptedRoom: roomIsEncrypted) ?? false
        var members: [RTCJoinedMember] = []
        var unknown: Set<UserId> = []
        if isJoinable, let slotApplication = slot?.application?.type {
            for entry in memberEntries {
                guard
                    entry.key.type == RTCIdentifier.memberEventType,
                    let member = RTCMember(content: entry.event.content),
                    member.membership == .join
                else { continue }
                // A join that doesn't count is the usual reason peers
                // never receive each other's keys, so say why.
                let excluded: String? =
                    if !entry.isSticky(at: now) { "no longer sticky" }
                    else if member.slotId != slotId { "different slot" }
                    else if member.application?.type != slotApplication { "different application" }
                    else if roomIsEncrypted, entry.event.encryptionInfo == nil { "not encrypted in an encrypted room" }
                    else if !roomIsEncrypted, entry.event.encryptionInfo != nil { "encrypted in an unencrypted room" }
                    else { nil }
                if let excluded {
                    MatrixRTCLog.session.info(
                        "Membership not counted: \(excluded, privacy: .public) user=\(entry.key.sender.value, privacy: .private(mask: .hash)) event=\(entry.event.eventId.value, privacy: .private(mask: .hash))")
                    continue
                }
                switch membership(entry.key.sender) {
                case .join:
                    members.append(RTCJoinedMember(
                        sender: entry.key.sender, member: member,
                        eventId: entry.event.eventId, expiresAt: entry.expiresAt,
                        encryptionInfo: entry.event.encryptionInfo))
                case nil:
                    MatrixRTCLog.session.info(
                        "Membership pending: sender's room membership unknown user=\(entry.key.sender.value, privacy: .private(mask: .hash))")
                    unknown.insert(entry.key.sender)
                default:
                    MatrixRTCLog.session.info(
                        "Membership not counted: sender not joined to the room user=\(entry.key.sender.value, privacy: .private(mask: .hash))")
                    continue
                }
            }
        }
        MatrixRTCLog.session.info(
            "Resolved session entries=\(memberEntries.count, privacy: .public) members=\(members.count, privacy: .public) slotJoinable=\(isJoinable, privacy: .public) encryptedRoom=\(roomIsEncrypted, privacy: .public)")
        members.sort {
            ($0.sender.value, $0.member.memberId) < ($1.sender.value, $1.member.memberId)
        }
        return RTCSessionState(
            slotId: slotId, slot: slot, isJoinable: isJoinable, members: members,
            unknownMembershipSenders: unknown,
            nextExpiry: members.map(\.expiresAt).min())
    }
}
