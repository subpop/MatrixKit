import Foundation

/// `m.media_preview_config` account data (Matrix v1.20): whether media and
/// invite avatars are shown automatically.
///
/// The event may be set globally and per room. Each property resolves
/// independently: the room value, else the global value, else `on`
/// (`resolved(global:room:)`). Unrecognised values read as `off`.
public struct MediaPreviewConfig: Hashable, Sendable {
    /// Account-data event type.
    public static let eventType = "m.media_preview_config"
    /// Content key for `mediaPreviews`.
    public static let mediaPreviewsKey = "media_previews"
    /// Content key for `inviteAvatars`.
    public static let inviteAvatarsKey = "invite_avatars"

    /// When media in a room is shown automatically.
    public enum MediaPreviews: String, Hashable, Sendable, CaseIterable {
        case off
        /// Only in private rooms (see `isPrivate(joinRule:)`).
        case `private`
        case on
    }

    /// Whether avatars are shown for rooms the user is invited to.
    public enum InviteAvatars: String, Hashable, Sendable, CaseIterable {
        case off
        case on
    }

    /// Nil when the event doesn't set the property.
    public var mediaPreviews: MediaPreviews?
    /// Nil when the event doesn't set the property.
    public var inviteAvatars: InviteAvatars?

    public init(mediaPreviews: MediaPreviews? = nil, inviteAvatars: InviteAvatars? = nil) {
        self.mediaPreviews = mediaPreviews
        self.inviteAvatars = inviteAvatars
    }

    /// Parses event content. A property that is present but not a
    /// recognised string reads as `off`, as the spec requires.
    public init(content: [String: AnyCodable]) {
        if let value = content[Self.mediaPreviewsKey] {
            mediaPreviews = value.stringValue.flatMap(MediaPreviews.init(rawValue:)) ?? .off
        }
        if let value = content[Self.inviteAvatarsKey] {
            inviteAvatars = value.stringValue.flatMap(InviteAvatars.init(rawValue:)) ?? .off
        }
    }

    /// The effective configuration for a room. Pass `room: nil` where room
    /// account data isn't available (for example, invites).
    public static func resolved(
        global: MediaPreviewConfig?, room: MediaPreviewConfig?
    ) -> Resolved {
        Resolved(
            mediaPreviews: room?.mediaPreviews ?? global?.mediaPreviews ?? .on,
            inviteAvatars: room?.inviteAvatars ?? global?.inviteAvatars ?? .on)
    }

    /// Whether a room counts as private for `MediaPreviews.private`: its
    /// join rule is `invite`, `knock`, `restricted` or `knock_restricted`.
    /// Any other rule, or an unknown one, is public.
    public static func isPrivate(joinRule: String?) -> Bool {
        switch joinRule {
        case "invite", "knock", "restricted", "knock_restricted": true
        default: false
        }
    }

    /// A fully resolved configuration.
    public struct Resolved: Hashable, Sendable {
        public var mediaPreviews: MediaPreviews
        public var inviteAvatars: InviteAvatars

        public init(mediaPreviews: MediaPreviews, inviteAvatars: InviteAvatars) {
            self.mediaPreviews = mediaPreviews
            self.inviteAvatars = inviteAvatars
        }

        /// Whether media may be shown automatically in a room with
        /// `joinRule`.
        public func showsMediaPreviews(joinRule: String?) -> Bool {
            switch mediaPreviews {
            case .on: true
            case .private: MediaPreviewConfig.isPrivate(joinRule: joinRule)
            case .off: false
            }
        }
    }
}
