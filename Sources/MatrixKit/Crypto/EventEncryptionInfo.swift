import Foundation

/// How a decrypted room event was encrypted: its Megolm session and the
/// Olm-validated keys of the device that created that session.
///
/// Attached locally by `RoomCrypto.decryptRoomEvent`, never part of the
/// wire event. When the session's origin was never established (for
/// example, a session restored from an older store before origins were
/// recorded), the keys are nil and the sender's device is unknown:
/// callers that need authenticity, such as MatrixRTC key distribution
/// (MSC4143), must treat that as unauthenticated.
public struct EventEncryptionInfo: Hashable, Sendable, Codable {
    /// Megolm session ID from the envelope.
    public var sessionId: String
    /// Curve25519 identity key of the device that created the session,
    /// as validated when the room key arrived over Olm.
    public var senderCurve25519: String?
    /// Ed25519 key that device claimed in the Olm-validated room key.
    public var senderEd25519: String?
    /// Whether the session reached us through a forwarding chain
    /// (`m.forwarded_room_key`) rather than directly from its creator.
    /// Forwarders vouch for the origin, so the attribution is weaker.
    public var isForwarded: Bool

    public init(
        sessionId: String, senderCurve25519: String?, senderEd25519: String?,
        isForwarded: Bool
    ) {
        self.sessionId = sessionId
        self.senderCurve25519 = senderCurve25519
        self.senderEd25519 = senderEd25519
        self.isForwarded = isForwarded
    }

    /// Whether the creating device's keys are known.
    public var hasKnownOrigin: Bool { senderCurve25519 != nil }

    private enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case senderCurve25519 = "sender_curve25519"
        case senderEd25519 = "sender_ed25519"
        case isForwarded = "is_forwarded"
    }
}

/// A published device matched to the keys that encrypted an event.
public struct SenderDevice: Hashable, Sendable {
    public var userId: UserId
    public var deviceId: DeviceId
    public var curve25519: String
    public var ed25519: String
    /// Whether the device is signed by its owner's self-signing key, and
    /// that key by the owner's master key (MSC4153 "cross-signed").
    public var isCrossSigned: Bool

    public init(
        userId: UserId, deviceId: DeviceId, curve25519: String, ed25519: String,
        isCrossSigned: Bool
    ) {
        self.userId = userId
        self.deviceId = deviceId
        self.curve25519 = curve25519
        self.ed25519 = ed25519
        self.isCrossSigned = isCrossSigned
    }
}
