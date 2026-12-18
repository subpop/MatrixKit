import Foundation
import MatrixKit

/// Stable MatrixRTC identifiers (MSC4143, MSC4195, MSC4196).
public enum RTCIdentifier {
    /// Slot state event type; the state key is the slot ID.
    public static let slotEventType = "m.rtc.slot"
    /// Sticky membership event type.
    public static let memberEventType = "m.rtc.member"
    /// Olm-encrypted to-device event carrying a member's media key.
    public static let encryptionKeyEventType = "m.rtc.encryption_key"
    /// The per-member key distribution mechanism.
    public static let perMemberEncryption = "m.per_member"
    /// Maximum slot ID length: the `state_key` size limit, in bytes.
    public static let maxSlotIdBytes = 255
}

/// A MatrixRTC slot: an `m.rtc.slot` state event that governs which
/// application may run under its slot ID (MSC4143).
///
/// Slot IDs are `{application_type}#{application_slot_id}`. MSC4143
/// forbids parsing them into components; they are only built from known
/// parts and checked to align with the slot's `application.type`.
public struct RTCSlot: Hashable, Sendable {
    public enum Status: String, Hashable, Sendable {
        case open
        case closed
    }

    /// The slot ID (`state_key`).
    public var slotId: String
    /// The effective status. Slots whose content is incomplete or
    /// misaligned are reported closed, as MSC4143 requires.
    public var status: Status
    /// The application allowed in this slot. Kept on closed slots when
    /// present, to simplify reopening.
    public var application: RTCApplication?
    /// The encryption mechanism; nil means encryption is disabled.
    public var encryption: RTCSlotEncryption?

    public init(
        slotId: String, status: Status, application: RTCApplication?,
        encryption: RTCSlotEncryption?
    ) {
        self.slotId = slotId
        self.status = status
        self.application = application
        self.encryption = encryption
    }

    /// The slot ID for an application instance.
    public static func slotId(applicationType: String, applicationSlotId: String) -> String {
        "\(applicationType)#\(applicationSlotId)"
    }

    /// Parse an `m.rtc.slot` state event. Nil for other event types,
    /// over-long slot IDs, or content without a string `status`.
    /// `status: open` is honoured only when `application.type` is
    /// present and the slot ID belongs to that application; otherwise
    /// the slot is closed.
    public init?(stateKey: String, content: [String: AnyCodable]) {
        guard
            stateKey.utf8.count <= RTCIdentifier.maxSlotIdBytes,
            let rawStatus = content["status"]?.stringValue
        else { return nil }
        let application = content["application"]?.objectValue.flatMap(RTCApplication.init)
        let encryption = content["encryption"]?.objectValue.flatMap(RTCSlotEncryption.init)
        let aligned = application.map { stateKey.hasPrefix("\($0.type)#") } ?? false
        self.init(
            slotId: stateKey,
            status: rawStatus == Status.open.rawValue && aligned ? .open : .closed,
            application: application, encryption: encryption)
    }

    /// Parse a stored state event, or nil when it is not a slot.
    public init?(event: MessageEvent) {
        guard
            event.type == RTCIdentifier.slotEventType,
            let stateKey = event.stateKey
        else { return nil }
        self.init(stateKey: stateKey, content: event.content)
    }

    /// Whether members may join: open, and in an encrypted room also
    /// configured for a known encryption mechanism (MSC4143 forbids
    /// joining slots with unknown encryption in encrypted rooms). In an
    /// unencrypted room, a slot with encryption is invalid and closed.
    public func isJoinable(inEncryptedRoom encryptedRoom: Bool) -> Bool {
        guard status == .open else { return false }
        if encryptedRoom {
            return encryption?.type == RTCIdentifier.perMemberEncryption
        }
        return encryption == nil
    }

    /// `m.rtc.slot` content for this slot.
    public var content: [String: AnyCodable] {
        var content: [String: AnyCodable] = ["status": .string(status.rawValue)]
        if let application { content["application"] = .object(application.content) }
        if let encryption { content["encryption"] = .object(encryption.content) }
        return content
    }
}

/// The `application` object of a slot or member event: its type plus
/// application-specific properties.
public struct RTCApplication: Hashable, Sendable {
    /// Globally unique application identifier (e.g. `m.call`).
    public var type: String
    /// Further properties, defined by the application's specification.
    public var properties: [String: AnyCodable]

    public init(type: String, properties: [String: AnyCodable] = [:]) {
        self.type = type
        self.properties = properties
    }

    /// Nil when `type` is missing or not a string.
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

/// The `encryption` object of a slot.
public struct RTCSlotEncryption: Hashable, Sendable {
    /// Encryption mechanism identifier (e.g. `m.per_member`).
    public var type: String
    public var properties: [String: AnyCodable]

    public init(type: String, properties: [String: AnyCodable] = [:]) {
        self.type = type
        self.properties = properties
    }

    public static let perMember = RTCSlotEncryption(type: RTCIdentifier.perMemberEncryption)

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
