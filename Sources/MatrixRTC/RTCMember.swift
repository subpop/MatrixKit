import Foundation
import MatrixKit

/// The content of an `m.rtc.member` sticky event (MSC4143): one
/// device's membership of one slot, identified by a fresh random
/// `member.id` per join.
public struct RTCMember: Hashable, Sendable {
    public enum Membership: String, Hashable, Sendable {
        case join
        case leave
    }

    /// The slot being joined (the `m.rtc.slot` state key).
    public var slotId: String
    /// Random identifier of this membership; also the `sticky_key`.
    public var memberId: String
    public var membership: Membership
    /// The application running in the slot; required when joined.
    public var application: RTCApplication?
    /// Transports this member publishes on and can subscribe to.
    public var transports: RTCTransports?
    /// Why the member left, when leaving after a real join.
    public var leaveReason: RTCLeaveReason?

    public init(
        slotId: String, memberId: String, membership: Membership,
        application: RTCApplication? = nil, transports: RTCTransports? = nil,
        leaveReason: RTCLeaveReason? = nil
    ) {
        self.slotId = slotId
        self.memberId = memberId
        self.membership = membership
        self.application = application
        self.transports = transports
        self.leaveReason = leaveReason
    }

    /// A joining membership with a fresh member ID.
    public static func join(
        slotId: String, application: RTCApplication, transports: RTCTransports?
    ) -> RTCMember {
        RTCMember(
            slotId: slotId, memberId: newMemberId(), membership: .join,
            application: application, transports: transports)
    }

    /// The leaving counterpart of this membership, keeping its ID.
    public func leaving(reason: RTCLeaveReason?) -> RTCMember {
        RTCMember(
            slotId: slotId, memberId: memberId, membership: .leave, leaveReason: reason)
    }

    /// A fresh member ID from the system CSPRNG (MSC4143 requires
    /// non-deterministic IDs, since transports pseudonymize with them).
    /// 128 bits, hex-encoded.
    public static func newMemberId() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in
            let hex = String(UInt8.random(in: .min ... .max, using: &generator), radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// Parse decrypted `m.rtc.member` content. Nil when required fields
    /// are missing or malformed, when `sticky_key` differs from
    /// `member.id`, or when a join has no application.
    public init?(content: [String: AnyCodable]) {
        guard
            let slotId = content["slot_id"]?.stringValue,
            let member = content["member"]?.objectValue,
            let memberId = member["id"]?.stringValue, !memberId.isEmpty,
            let membership = member["membership"]?.stringValue.flatMap(Membership.init),
            content[StickyEvents.contentKey]?.stringValue == memberId
        else { return nil }
        let application = content["application"]?.objectValue.flatMap(RTCApplication.init)
        if membership == .join, application == nil { return nil }
        self.init(
            slotId: slotId, memberId: memberId, membership: membership,
            application: application,
            transports: content["transports"]?.objectValue.map(RTCTransports.init),
            leaveReason: membership == .leave
                ? content["leave_reason"]?.objectValue.flatMap(RTCLeaveReason.init) : nil)
    }

    /// `m.rtc.member` content, including the `sticky_key`.
    public var content: [String: AnyCodable] {
        var content: [String: AnyCodable] = [
            "slot_id": .string(slotId),
            "member": .object([
                "id": .string(memberId),
                "membership": .string(membership.rawValue),
            ]),
            StickyEvents.contentKey: .string(memberId),
        ]
        if let application { content["application"] = .object(application.content) }
        if let transports { content["transports"] = .object(transports.content) }
        if let leaveReason { content["leave_reason"] = .object(leaveReason.content) }
        return content
    }
}

/// The `transports` object of a membership.
public struct RTCTransports: Hashable, Sendable {
    /// Transports the member publishes media on.
    public var published: [RTCTransport]
    /// Transport types the member can subscribe to.
    public var canSubscribe: [String]

    public init(published: [RTCTransport], canSubscribe: [String]) {
        self.published = published
        self.canSubscribe = canSubscribe
    }

    /// Lenient: malformed entries are skipped individually.
    public init(_ object: [String: AnyCodable]) {
        self.init(
            published: (object["published"]?.arrayValue ?? [])
                .compactMap { $0.objectValue.flatMap(RTCTransport.init) },
            canSubscribe: (object["can_subscribe"]?.arrayValue ?? []).compactMap(\.stringValue))
    }

    public var content: [String: AnyCodable] {
        [
            "published": .array(published.map { .object($0.content) }),
            "can_subscribe": .array(canSubscribe.map(AnyCodable.string)),
        ]
    }
}

/// One published transport: a type plus transport-specific properties.
public struct RTCTransport: Hashable, Sendable {
    public var type: String
    public var properties: [String: AnyCodable]

    public init(type: String, properties: [String: AnyCodable] = [:]) {
        self.type = type
        self.properties = properties
    }

    public init?(_ object: [String: AnyCodable]) {
        guard let type = object["type"]?.stringValue else { return nil }
        var properties = object
        properties["type"] = nil
        self.init(type: type, properties: properties)
    }

    public var content: [String: AnyCodable] {
        properties.merging(["type": .string(type)]) { _, new in new }
    }
}

/// Why a member left (`leave_reason`).
public struct RTCLeaveReason: Hashable, Sendable {
    /// Generic codes (MSC4143); applications and transports add more.
    public enum Code {
        /// Left intentionally, e.g. hung up.
        public static let leave = "leave"
        /// Left via the scheduled delayed leave event.
        public static let delayedLeave = "delayed_leave"
        /// The slot was closed mid-session.
        public static let slotClosed = "slot_closed"
    }

    public var code: String
    /// Optional human-readable explanation.
    public var reason: String?

    public init(code: String, reason: String? = nil) {
        self.code = code
        self.reason = reason
    }

    public init?(_ object: [String: AnyCodable]) {
        guard let code = object["code"]?.stringValue else { return nil }
        self.init(code: code, reason: object["reason"]?.stringValue)
    }

    public var content: [String: AnyCodable] {
        var content: [String: AnyCodable] = ["code": .string(code)]
        if let reason { content["reason"] = .string(reason) }
        return content
    }
}
