import Foundation
import MatrixKit

/// The voice and video calling application, `m.call` (MSC4196).
///
/// One instance per room, in the slot `m.call#room`. Member events may
/// disclose an `intent` and the client's `capabilities`; both are
/// optional and visible to every room member.
public struct CallApplication: Hashable, Sendable {
    public static let type = "m.call"
    /// The only `m.call` slot ID; other `m.call#…` slots are ignored.
    public static let slotId = RTCSlot.slotId(applicationType: type, applicationSlotId: "room")

    /// Whether a member joins to talk only or with video.
    public enum Intent: String, Hashable, Sendable {
        case audio = "m.audio"
        case video = "m.video"
    }

    /// Call capabilities a client may disclose.
    public enum Capability {
        /// Can render audio streams (not necessarily send audio).
        public static let renderAudio = "m.render_audio"
        /// Can render video streams (not necessarily send video).
        public static let renderVideo = "m.render_video"
        /// Breaks end-to-end encryption by bridging decrypted media,
        /// e.g. a SIP bridge. Clients may warn users about it.
        public static let exposesE2EE = "m.exposes_e2ee"
    }

    /// `leave_reason.code` values `m.call` adds to the generic ones.
    public enum LeaveCode {
        /// Failed to negotiate the chosen transport (ICE/DTLS, …).
        public static let transportError = "transport_error"
        /// Failed to capture or transmit media after joining.
        public static let mediaError = "media_error"
        /// Could not decode or encode the call media.
        public static let codecMismatch = "codec_mismatch"
    }

    /// Nil when undisclosed, or when the value is not a known intent.
    public var intent: Intent?
    /// Disclosed capabilities. Nil means undetermined; an empty set
    /// means the client supports none.
    public var capabilities: Set<String>?

    public init(intent: Intent? = nil, capabilities: Set<String>? = nil) {
        self.intent = intent
        self.capabilities = capabilities
    }

    /// Read an `m.call` application object; nil for other applications.
    public init?(_ application: RTCApplication) {
        guard application.type == Self.type else { return nil }
        self.init(
            intent: application.properties["intent"]?.stringValue.flatMap(Intent.init),
            capabilities: application.properties["capabilities"]?.arrayValue
                .map { Set($0.compactMap(\.stringValue)) })
    }

    /// Whether the member supports `capability`; nil when undetermined.
    public func supports(_ capability: String) -> Bool? {
        capabilities.map { $0.contains(capability) }
    }

    public var application: RTCApplication {
        var properties: [String: AnyCodable] = [:]
        if let intent { properties["intent"] = .string(intent.rawValue) }
        if let capabilities {
            properties["capabilities"] = .array(capabilities.sorted().map(AnyCodable.string))
        }
        return RTCApplication(type: Self.type, properties: properties)
    }

    /// The open slot content `m.call` uses, with per-member encryption
    /// exactly when the room is encrypted (MSC4143 requires it there
    /// and forbids it otherwise).
    public static func openSlot(encryptedRoom: Bool) -> RTCSlot {
        RTCSlot(
            slotId: slotId, status: .open, application: RTCApplication(type: type),
            encryption: encryptedRoom ? .perMember : nil)
    }
}

/// The LiveKit SFU transport, `m.livekit` (MSC4195).
public struct LiveKitTransport: Hashable, Sendable {
    public static let type = "m.livekit"

    /// The SFU's WebSocket URL.
    public var url: URL
    /// The server that owns the SFU, when publishing on a remote SFU.
    /// Absent means the publisher's own server (from `sender`).
    public var serverName: String?

    public init(url: URL, serverName: String? = nil) {
        self.url = url
        self.serverName = serverName
    }

    /// Nil for other transports, or a missing or non-WebSocket `url`.
    public init?(_ transport: RTCTransport) {
        guard
            transport.type == Self.type,
            let raw = transport.properties["url"]?.stringValue,
            let url = URL(string: raw),
            let scheme = url.scheme?.lowercased(), scheme == "wss" || scheme == "ws",
            url.host() != nil
        else { return nil }
        self.init(url: url, serverName: transport.properties["server_name"]?.stringValue)
    }

    /// The server to request SFU tokens from: `server_name` if set,
    /// otherwise the publishing member's server.
    public func tokenServerName(sender: UserId) -> String? {
        serverName ?? sender.serverName
    }

    public var transport: RTCTransport {
        var properties: [String: AnyCodable] = ["url": .string(url.absoluteString)]
        if let serverName { properties["server_name"] = .string(serverName) }
        return RTCTransport(type: Self.type, properties: properties)
    }
}
