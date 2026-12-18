import Foundation
import MatrixKit

/// Whether the homeserver supports stable MatrixRTC.
public enum RTCServerSupport {
    /// `unstable_features` flags servers advertise once the stable
    /// MatrixRTC, LiveKit, and delayed-event endpoints are available, until
    /// a spec release includes them. Memberships are sticky events
    /// (MSC4354), which define only the unstable flag (see
    /// `StickyEvents`); a server can offer stable MatrixRTC without them,
    /// and calls would then have no members to share media keys with.
    public static let requiredFlags = [
        "org.matrix.msc4143.stable",
        "org.matrix.msc4195.stable",
        "org.matrix.msc4140.stable",
        StickyEvents.unstableFeature,
    ]

    /// All flags advertised, and delayed events enabled by the
    /// `m.delayed_events` capability (needed for leave-on-disconnect).
    public static func isSupported(
        versions: ServerVersions?, capabilities: ServerCapabilities?
    ) -> Bool {
        guard let versions, let capabilities else { return false }
        return requiredFlags.allSatisfy(versions.hasUnstableFeature)
            && capabilities.supportsDelayedEvents
    }
}

/// Power-level checks for MatrixRTC events.
public enum RTCPermissions {
    /// Whether `user` may send the `m.rtc.slot` state event (open or
    /// close slots).
    public static func canOpenSlot(
        _ user: UserId, powerLevels: [String: AnyCodable]?,
        createSender: UserId?, createContent: [String: AnyCodable]?
    ) -> Bool {
        let threshold = powerLevels.map { content in
            content["events"]?.objectValue?[RTCIdentifier.slotEventType]?.intValue
                ?? content["state_default"]?.intValue ?? 50
        } ?? 0  // No power levels event: state_default is 0.
        return level(of: user, powerLevels, createSender, createContent) >= threshold
    }

    /// Whether `user` may send `m.rtc.member` message events (join).
    public static func canJoin(
        _ user: UserId, powerLevels: [String: AnyCodable]?,
        createSender: UserId?, createContent: [String: AnyCodable]?
    ) -> Bool {
        let threshold = powerLevels.map { content in
            content["events"]?.objectValue?[RTCIdentifier.memberEventType]?.intValue
                ?? content["events_default"]?.intValue ?? 0
        } ?? 0
        return level(of: user, powerLevels, createSender, createContent) >= threshold
    }

    /// The user's effective level: unlimited for room v12+ creators,
    /// 100 for the creator of a room without power levels, else the
    /// power-levels value.
    private static func level(
        of user: UserId, _ powerLevels: [String: AnyCodable]?,
        _ createSender: UserId?, _ createContent: [String: AnyCodable]?
    ) -> Int {
        if let createSender, let createContent {
            let (creators, infinite) = RoomMemberDetails.creators(
                sender: createSender, createContent: createContent)
            if infinite, creators.contains(user) { return .max }
        }
        guard let powerLevels else { return user == createSender ? 100 : 0 }
        return RoomPermissions.powerLevel(of: user, in: powerLevels)
    }
}

/// Whether a call can be started or joined in a room, and why not.
public enum RTCCallAvailability: Hashable, Sendable {
    /// The `m.call` slot is open and joinable.
    case available
    /// The homeserver lacks stable MatrixRTC support.
    case serverUnsupported
    /// The room has no open `m.call` slot. `canOpen` says whether this
    /// user may open one.
    case slotClosed(canOpen: Bool)
    /// The slot is open but unusable here: its encryption does not
    /// match the room's (e.g. the room became encrypted). `canFix` says
    /// whether this user may update it.
    case slotMisconfigured(canFix: Bool)
    /// The user may not send `m.rtc.member` events in this room.
    case notPermitted

    public static func evaluate(
        serverSupported: Bool, slot: RTCSlot?, roomIsEncrypted: Bool,
        canOpenSlot: Bool, canJoin: Bool
    ) -> RTCCallAvailability {
        guard serverSupported else { return .serverUnsupported }
        guard let slot, slot.status == .open else { return .slotClosed(canOpen: canOpenSlot) }
        guard slot.isJoinable(inEncryptedRoom: roomIsEncrypted) else {
            return .slotMisconfigured(canFix: canOpenSlot)
        }
        return canJoin ? .available : .notPermitted
    }
}
