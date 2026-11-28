/// Messaging models: message content, relations, timeline events.
import Foundation

/// `m.relates_to` — links a message to another event (reply, edit, reaction...).
public struct RelatesTo: Hashable, Sendable, Codable {
    /// Related event ID (the edited/reacted-to event). Absent for replies,
    /// which use `inReplyTo` instead.
    public var eventId: EventId?
    /// Relation type (`.replacement` for edits, `.annotation` for reactions).
    public var relType: RelationType?
    /// Reply target for rich replies.
    public var inReplyTo: InReplyTo?

    public init(
        eventId: EventId? = nil,
        relType: RelationType? = nil,
        inReplyTo: InReplyTo? = nil
    ) {
        self.eventId = eventId
        self.relType = relType
        self.inReplyTo = inReplyTo
    }

    /// Convenience for a rich reply (`m.in_reply_to`).
    public static func reply(to eventId: EventId) -> RelatesTo {
        RelatesTo(inReplyTo: InReplyTo(eventId: eventId))
    }

    /// Convenience for an edit (`m.replace`).
    public static func edit(of eventId: EventId) -> RelatesTo {
        RelatesTo(eventId: eventId, relType: .replacement)
    }

    /// Convenience for a reaction (`m.annotation`).
    public static func reaction(to eventId: EventId, key: String) -> RelatesTo {
        RelatesTo(eventId: eventId, relType: .annotation)
    }

    /// Convenience for a threaded reply: `m.thread` rooted at `root`,
    /// with an `m.in_reply_to` fallback to the direct parent.
    public static func thread(root: EventId, replyTo parent: EventId? = nil) -> RelatesTo {
        RelatesTo(
            eventId: root, relType: .thread,
            inReplyTo: parent.map(InReplyTo.init(eventId:)))
    }

    private enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case relType = "rel_type"
        case inReplyTo = "m.in_reply_to"
    }
}

/// The `m.in_reply_to` fallback target.
public struct InReplyTo: Hashable, Sendable, Codable {
    /// The replied-to event's ID.
    public var eventId: EventId

    public init(eventId: EventId) {
        self.eventId = eventId
    }

    private enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
    }
}

/// `m.mentions` — notification routing for user and room mentions.
public struct Mentions: Hashable, Sendable, Codable {
    /// User IDs to notify.
    public var userIds: [UserId]?
    /// Whether the whole room is mentioned (`@room`).
    public var room: Bool?

    public init(userIds: [UserId]? = nil, room: Bool? = nil) {
        self.userIds = userIds
        self.room = room
    }

    private enum CodingKeys: String, CodingKey {
        case userIds = "user_ids"
        case room
    }
}

/// `m.room.message` content.
public struct MessageContent: Hashable, Sendable, Codable {
    /// Message type (`m.text`, `m.image`, …). Drives `MessageKind` rendering.
    public var msgtype: MessageType
    /// Plain-text body. Always present; doubles as the HTML fallback.
    /// For media messages this is the human-readable description, which
    /// serves as the caption when it differs from ``filename``.
    public var body: String
    /// Original filename for media messages (`m.image`, `m.video`, …).
    /// Compare against ``body`` to recover the sender's caption text.
    public var filename: String?
    /// HTML body, when `format` is `org.matrix.custom.html`.
    public var formattedBody: String?
    /// Body format marker (`org.matrix.custom.html` for rich text).
    public var format: String?
    /// Reply/edit/reaction linkage, if any.
    public var relatesTo: RelatesTo?
    /// Mention routing, if any.
    public var mentions: Mentions?
    /// Encrypted file reference (top-level `file` for encrypted media).
    public var file: EncryptedFile?
    /// MXC URI for media messages.
    public var url: String?
    /// File dimensions, duration, thumbnails, … for media messages.
    public var info: MediaInfo?
    /// Gallery items (MSC4274) for `.gallery` messages.
    public var itemtypes: [GalleryItem]?

    public init(
        msgtype: MessageType = .text,
        body: String,
        filename: String? = nil,
        formattedBody: String? = nil,
        format: String? = nil,
        relatesTo: RelatesTo? = nil,
        mentions: Mentions? = nil,
        file: EncryptedFile? = nil,
        url: String? = nil,
        info: MediaInfo? = nil,
        itemtypes: [GalleryItem]? = nil
    ) {
        self.msgtype = msgtype
        self.body = body
        self.filename = filename
        self.formattedBody = formattedBody
        self.format = format
        self.relatesTo = relatesTo
        self.mentions = mentions
        self.file = file
        self.url = url
        self.info = info
        self.itemtypes = itemtypes
    }

    /// Plain-text message.
    public static func text(
        _ body: String, relatesTo: RelatesTo? = nil, mentions: Mentions? = nil
    ) -> MessageContent {
        MessageContent(msgtype: .text, body: body, relatesTo: relatesTo, mentions: mentions)
    }

    /// Thread root when this content carries an `m.thread` relation.
    public var threadRootEventId: EventId? {
        guard relatesTo?.relType == .thread else { return nil }
        return relatesTo?.eventId
    }

    /// HTML-formatted message (with plain-text fallback).
    public static func html(
        _ body: String, formattedBody: String, relatesTo: RelatesTo? = nil,
        mentions: Mentions? = nil, msgtype: MessageType = .text
    ) -> MessageContent {
        MessageContent(
            msgtype: msgtype,
            body: body,
            formattedBody: formattedBody,
            format: "org.matrix.custom.html",
            relatesTo: relatesTo,
            mentions: mentions
        )
    }

    /// Markdown message: `body` carries the raw markdown; `formatted_body`
    /// carries the generated Matrix HTML subset (always present).
    public static func markdown(
        _ body: String, relatesTo: RelatesTo? = nil, mentions: Mentions? = nil,
        msgtype: MessageType = .text
    ) -> MessageContent {
        html(
            body, formattedBody: MatrixHTMLGenerator.html(fromMarkdown: body),
            relatesTo: relatesTo, mentions: mentions, msgtype: msgtype)
    }

    private enum CodingKeys: String, CodingKey {
        case msgtype
        case body
        case filename
        case formattedBody = "formatted_body"
        case format
        case relatesTo = "m.relates_to"
        case mentions = "m.mentions"
        case file
        case url
        case info
        case itemtypes
    }
}

/// One attachment of a gallery message (MSC4274). Shares the schema of
/// the media msgtypes, with `itemtype` in place of `msgtype`.
public struct GalleryItem: Hashable, Sendable, Codable {
    /// `.image`, `.video`, `.audio`, or `.file`.
    public var itemtype: MessageType
    /// Per-item caption or description.
    public var body: String?
    public var filename: String?
    /// MXC URI for unencrypted items.
    public var url: String?
    /// Encrypted file reference for encrypted items.
    public var file: EncryptedFile?
    public var info: MediaInfo?

    public init(
        itemtype: MessageType,
        body: String? = nil,
        filename: String? = nil,
        url: String? = nil,
        file: EncryptedFile? = nil,
        info: MediaInfo? = nil
    ) {
        self.itemtype = itemtype
        self.body = body
        self.filename = filename
        self.url = url
        self.file = file
        self.info = info
    }
}

/// Attachment metadata for media messages (`m.image`, `m.video`, ...).
public struct MediaInfo: Hashable, Sendable, Codable {
    /// MIME type (e.g. `image/png`).
    public var mimeType: String?
    /// File size in bytes.
    public var size: Int?
    /// Image/video width in pixels.
    public var width: Int?
    /// Image/video height in pixels.
    public var height: Int?
    /// Audio/video duration in milliseconds.
    public var duration: Int?
    /// Whether the original image is animated; nil when the sender could
    /// not tell. Receivers should not trust it.
    public var isAnimated: Bool?
    /// MXC URI of the thumbnail, if the server generated one.
    public var thumbnailUrl: String?
    /// Thumbnail dimensions and size.
    public var thumbnailInfo: ThumbnailInfo?
    /// Encrypted thumbnail reference.
    public var thumbnailFile: EncryptedFile?

    public init(
        mimeType: String? = nil,
        size: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        duration: Int? = nil,
        isAnimated: Bool? = nil,
        thumbnailUrl: String? = nil,
        thumbnailInfo: ThumbnailInfo? = nil,
        thumbnailFile: EncryptedFile? = nil
    ) {
        self.mimeType = mimeType
        self.size = size
        self.width = width
        self.height = height
        self.duration = duration
        self.isAnimated = isAnimated
        self.thumbnailUrl = thumbnailUrl
        self.thumbnailInfo = thumbnailInfo
        self.thumbnailFile = thumbnailFile
    }

    private enum CodingKeys: String, CodingKey {
        case mimeType = "mimetype"
        case size
        case width = "w"
        case height = "h"
        case duration
        case isAnimated = "is_animated"
        case thumbnailUrl = "thumbnail_url"
        case thumbnailInfo = "thumbnail_info"
        case thumbnailFile = "thumbnail_file"
    }
}
/// Content of an `m.sticker` event.
public struct StickerContent: Hashable, Sendable, Codable {
    /// Description of the sticker, shown as a tooltip.
    public var body: String
    /// `mxc://` URI of the sticker image.
    public var url: String
    /// Image metadata (display size, mimetype, thumbnail).
    public var info: MediaInfo
    /// Reply or thread relation to another event.
    public var relatesTo: RelatesTo?

    public init(
        body: String, url: String, info: MediaInfo = MediaInfo(),
        relatesTo: RelatesTo? = nil
    ) {
        self.body = body
        self.url = url
        self.info = info
        self.relatesTo = relatesTo
    }

    private enum CodingKeys: String, CodingKey {
        case body
        case url
        case info
        case relatesTo = "m.relates_to"
    }
}

/// Thumbnail metadata nested inside `MediaInfo`.
public struct ThumbnailInfo: Hashable, Sendable, Codable {

    /// Thumbnail MIME type.
    public var mimeType: String?
    /// Thumbnail size in bytes.
    public var size: Int?
    /// Thumbnail width in pixels.
    public var width: Int?
    /// Thumbnail height in pixels.
    public var height: Int?

    public init(mimeType: String? = nil, size: Int? = nil, width: Int? = nil, height: Int? = nil) {
        self.mimeType = mimeType
        self.size = size
        self.width = width
        self.height = height
    }

    private enum CodingKeys: String, CodingKey {
        case mimeType = "mimetype"
        case size
        case width = "w"
        case height = "h"
    }
}

/// JWK octet key for encrypted attachments (`A256CTR`).
public struct AttachmentKey: Hashable, Sendable, Codable {
    /// Key type (always `oct` here).
    public var keyType: String
    /// Key operations.
    public var keyOps: [String]
    /// Algorithm (always `A256CTR` here).
    public var algorithm: String
    /// Key material (base64url, no padding).
    public var key: String
    /// Whether the key is extractable.
    public var extractable: Bool

    public init(
        keyType: String = "oct",
        keyOps: [String] = ["encrypt", "decrypt"],
        algorithm: String = "A256CTR",
        key: String,
        extractable: Bool = true
    ) {
        self.keyType = keyType
        self.keyOps = keyOps
        self.algorithm = algorithm
        self.key = key
        self.extractable = extractable
    }

    private enum CodingKeys: String, CodingKey {
        case keyType = "kty"
        case keyOps = "key_ops"
        case algorithm = "alg"
        case key = "k"
        case extractable = "ext"
    }
}

/// Encrypted file reference (`file` / `thumbnail_file`).
public struct EncryptedFile: Hashable, Sendable, Codable {
    /// MXC URI of the ciphertext.
    public var url: String
    /// Decryption key.
    public var key: AttachmentKey
    /// Counter block (standard base64, no padding): 16 bytes on the wire.
    public var iv: String
    /// Integrity hashes (`sha256` of the ciphertext, standard base64).
    public var hashes: [String: String]
    /// Attachment protocol version (`v0`/`v1`/`v2`). Absent on the wire
    /// means v0; counter width follows the label (64-bit for v1/v2).
    public var version: String

    public init(
        url: String,
        key: AttachmentKey,
        iv: String,
        hashes: [String: String] = [:],
        version: String = "v2"
    ) {
        self.url = url
        self.key = key
        self.iv = iv
        self.hashes = hashes
        self.version = version
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(String.self, forKey: .url)
        key = try container.decode(AttachmentKey.self, forKey: .key)
        iv = try container.decode(String.self, forKey: .iv)
        hashes = try container.decode([String: String].self, forKey: .hashes)
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? "v0"
    }

    private enum CodingKeys: String, CodingKey {
        case url
        case key
        case iv
        case hashes
        case version = "v"
    }
}

/// The top-level `sticky` object on a sticky event (MSC4354).
public struct StickyInfo: Hashable, Sendable, Codable {
    /// Requested stickiness in milliseconds. Servers clamp it to one
    /// hour. Absent or non-positive values mean the event is not sticky.
    public var durationMs: Int?

    public init(durationMs: Int?) {
        self.durationMs = durationMs
    }

    private enum CodingKeys: String, CodingKey {
        case durationMs = "duration_ms"
    }
}

/// A timeline message event as decoded from sync or `/messages`.
public struct MessageEvent: Hashable, Sendable, Codable {
    /// Matrix event type (`m.room.message`, `m.room.member`, …).
    public var type: String
    /// Unique event ID. Use for replies, reactions, and receipts.
    public var eventId: EventId
    /// Sender's user ID.
    public var sender: UserId
    /// Room ID. Absent in sync timelines (implied by the enclosing section).
    public var roomId: RoomId?
    /// State key for state events (e.g. the user ID for `m.room.member`).
    public var stateKey: String?
    /// Target of an `m.room.redaction` event (the redacted event's ID).
    public var redacts: EventId?
    /// Send time in milliseconds since the Unix epoch. See `timestamp`.
    public var originServerTs: Int
    /// Type-erased event payload. Decode via `messageContent` for messages.
    public var content: [String: AnyCodable]
    /// Server-supplied metadata (transaction IDs, `redacted_because`, …).
    public var unsigned: [String: AnyCodable]?
    /// Top-level sticky object (MSC4354, `StickyEvents.eventField`),
    /// present on sticky events.
    /// Not protected from redaction: a redacted event loses it.
    public var sticky: StickyInfo?
    /// How the event was encrypted, set locally by decryption. Never
    /// encoded or decoded, so the wire and stored JSON are unchanged.
    public var encryptionInfo: EventEncryptionInfo? = nil

    public init(
        type: String,
        eventId: EventId,
        sender: UserId,
        roomId: RoomId? = nil,
        stateKey: String? = nil,
        redacts: EventId? = nil,
        originServerTs: Int,
        content: [String: AnyCodable],
        unsigned: [String: AnyCodable]? = nil,
        sticky: StickyInfo? = nil,
        encryptionInfo: EventEncryptionInfo? = nil
    ) {
        self.type = type
        self.eventId = eventId
        self.sender = sender
        self.roomId = roomId
        self.stateKey = stateKey
        self.redacts = redacts
        self.originServerTs = originServerTs
        self.content = content
        self.unsigned = unsigned
        self.sticky = sticky
        self.encryptionInfo = encryptionInfo
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case eventId = "event_id"
        case sender
        case roomId = "room_id"
        case stateKey = "state_key"
        case redacts
        case originServerTs = "origin_server_ts"
        case content
        case unsigned
        case sticky = "msc4354_sticky"  // StickyEvents.eventField
    }

    /// Milliseconds until this event stops being sticky, from
    /// `unsigned` (MSC4354, `StickyEvents.remainingDurationField`). Authoritative
    /// for clients; the server omits it once the event has expired.
    /// Nil when absent or not a positive JSON integer.
    public var stickyDurationRemainingMs: Int? {
        guard case .int(let remaining) = unsigned?[StickyEvents.remainingDurationField],
            remaining > 0
        else { return nil }
        return remaining
    }

    /// The content sticky key (`StickyEvents.contentKey`) that places a
    /// sticky event in an ephemeral map (MSC4354 addendum). Read from
    /// decrypted content.
    public var stickyKey: String? {
        content[StickyEvents.contentKey]?.stringValue
    }

    /// The event timestamp as a `Date`.
    public var timestamp: Date {
        Date(timeIntervalSince1970: TimeInterval(originServerTs) / 1000)
    }

    /// The event's `m.relates_to`, whatever its type. Message content only
    /// decodes for `m.room.message`, but stickers and other events carry
    /// reply and thread relations too.
    public var relatesTo: RelatesTo? {
        guard
            let relation = content["m.relates_to"],
            let data = try? JSONEncoder().encode(relation)
        else { return nil }
        return try? JSONDecoder().decode(RelatesTo.self, from: data)
    }

    /// Thread root when the event carries an `m.thread` relation.
    public var threadRootEventId: EventId? {
        guard relatesTo?.relType == .thread else { return nil }
        return relatesTo?.eventId
    }

    /// Decode `content` as `m.room.message`.
    public var messageContent: MessageContent? {
        // Re-encode through JSON to decode the concrete content type.
        guard
            let data = try? JSONEncoder().encode(content),
            let decoded = try? JSONDecoder().decode(MessageContent.self, from: data)
        else { return nil }
        return decoded
    }

    /// Decode `content` as `m.sticker`.
    public var stickerContent: StickerContent? {
        // Re-encode through JSON to decode the concrete content type.
        guard
            let data = try? JSONEncoder().encode(content),
            let decoded = try? JSONDecoder().decode(StickerContent.self, from: data)
        else { return nil }
        return decoded
    }

    /// Decode `content` as a stable or MSC3381 unstable poll start.
    /// Legacy or malformed poll shapes do not decode.
    public var pollStartContent: PollStartContent? {
        // Re-encode through JSON to decode the concrete content type.
        guard
            let data = try? JSONEncoder().encode(content),
            let decoded = try? JSONDecoder().decode(PollStartContent.self, from: data)
        else { return nil }
        return decoded
    }

    /// Decode just the `m.relates_to` relation straight from the wire shape.
    ///
    /// Unlike `messageContent`, this does not require `msgtype`, so it also
    /// resolves relations on `EditContent`: edits reuse the `m.room.message`
    /// type but carry `body` + `m.new_content` + `m.relates_to` and no
    /// `msgtype`, which never decodes as `MessageContent`.
    public var wireRelation: RelatesTo? {
        guard
            let raw = content["m.relates_to"],
            let data = try? JSONEncoder().encode(raw),
            let decoded = try? JSONDecoder().decode(RelatesTo.self, from: data)
        else { return nil }
        return decoded
    }

    /// Whether this event is a redaction.
    public var isRedacted: Bool {
        type == EventType.redaction.rawValue
            || (unsigned?["redacted_because"] != nil)
    }
}

/// `PUT /rooms/{roomId}/send/{eventType}/{txnId}` response body.
public struct SendEventResponse: Hashable, Sendable, Codable {
    /// Server-assigned ID of the sent event.
    public var eventId: EventId

    public init(eventId: EventId) {
        self.eventId = eventId
    }

    private enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
    }
}

/// `PUT /rooms/{roomId}/redact/{eventId}/{txnId}` request body.
public struct RedactRequest: Hashable, Sendable, Codable {
    /// Human-readable reason shown in the redaction event.
    public var reason: String?

    public init(reason: String? = nil) {
        self.reason = reason
    }
}

/// `m.reaction` content (`m.annotation` relation + emoji key).
public struct ReactionContent: Hashable, Sendable, Codable {
    /// Target event plus emoji key.
    public var relatesTo: ReactionRelation

    public init(relatesTo: ReactionRelation) {
        self.relatesTo = relatesTo
    }

    public static func reaction(to eventId: EventId, key: String) -> ReactionContent {
        ReactionContent(relatesTo: ReactionRelation(eventId: eventId, key: key))
    }

    private enum CodingKeys: String, CodingKey {
        case relatesTo = "m.relates_to"
    }
}

/// The `m.relates_to` payload of a reaction.
public struct ReactionRelation: Hashable, Sendable, Codable {
    /// The reacted-to event's ID.
    public var eventId: EventId
    /// Always `m.annotation` for reactions.
    public var relType: String
    /// Emoji (or custom) key, e.g. `👍`.
    public var key: String

    public init(eventId: EventId, key: String) {
        self.eventId = eventId
        self.relType = RelationType.annotation.rawValue
        self.key = key
    }

    private enum CodingKeys: String, CodingKey {
        case eventId = "event_id"
        case relType = "rel_type"
        case key
    }
}

/// `m.room.encrypted` content: Megolm (`m.megolm.v1.aes-sha2`) or Olm
/// (`m.olm.v1.curve25519-aes-sha2`) ciphertext. `ciphertext` is a base64
/// string for Megolm and a device-key → payload map for Olm, so it stays
/// type-erased; inspect `stringValue` / `objectValue`.
public struct EncryptedEventContent: Hashable, Sendable, Codable {
    /// Encryption algorithm (`m.megolm.v1.aes-sha2`, …).
    public var algorithm: String
    /// Curve25519 identity key of the sending device, when present.
    public var senderKey: String?
    /// Sending device ID (Olm events).
    public var deviceId: String?
    /// Megolm session ID the event was encrypted with.
    public var sessionId: String?
    /// Algorithm-dependent ciphertext payload.
    public var ciphertext: AnyCodable?

    public init(
        algorithm: String,
        senderKey: String? = nil,
        deviceId: String? = nil,
        sessionId: String? = nil,
        ciphertext: AnyCodable? = nil
    ) {
        self.algorithm = algorithm
        self.senderKey = senderKey
        self.deviceId = deviceId
        self.sessionId = sessionId
        self.ciphertext = ciphertext
    }

    private enum CodingKeys: String, CodingKey {
        case algorithm
        case senderKey = "sender_key"
        case deviceId = "device_id"
        case sessionId = "session_id"
        case ciphertext
    }
}

/// Poll response content. The stable format uses `m.selections`; the
/// MSC3381 unstable format nests `answers` under its namespaced block.
/// Encoding uses the unstable format for rooms without an extensible-events
/// room version.
public struct PollResponseContent: Hashable, Sendable, Codable {
    /// `m.reference` relation pointing at the `m.poll.start` event.
    public var relatesTo: RelatesTo
    /// Selected answer IDs (empty retracts the vote).
    public var answers: [String]

    public init(relatesTo: RelatesTo, answers: [String] = []) {
        self.relatesTo = relatesTo
        self.answers = answers
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relatesTo = try container.decode(RelatesTo.self, forKey: .relatesTo)
        if let stableAnswers = try container.decodeIfPresent(
            [String].self, forKey: .stableSelections)
        {
            answers = stableAnswers
        } else {
            answers = try container.decode(
                UnstableResponse.self, forKey: .unstableResponse).answers
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relatesTo, forKey: .relatesTo)
        try container.encode(
            UnstableResponse(answers: answers), forKey: .unstableResponse)
    }

    private enum CodingKeys: String, CodingKey {
        case relatesTo = "m.relates_to"
        case stableSelections = "m.selections"
        case unstableResponse = "org.matrix.msc3381.poll.response"
    }

    private struct UnstableResponse: Codable {
        var answers: [String]
    }
}

/// Poll end content. Stable polls carry an `m.text` representation;
/// MSC3381 unstable polls carry a plain `org.matrix.msc1767.text` string
/// and the required empty `org.matrix.msc3381.poll.end` block. Encoding
/// uses the unstable format for rooms without an extensible-events room
/// version.
public struct PollEndContent: Hashable, Sendable, Codable {
    /// `m.reference` relation pointing at the `m.poll.start` event.
    public var relatesTo: RelatesTo
    /// Plain-text fallback.
    public var fallbackText: String

    public init(relatesTo: RelatesTo, fallbackText: String = "Poll ended") {
        self.relatesTo = relatesTo
        self.fallbackText = fallbackText
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        relatesTo = try container.decode(RelatesTo.self, forKey: .relatesTo)
        if let representations = try container.decodeIfPresent(
            [TextRepresentation].self, forKey: .stableFallback)
        {
            fallbackText = representations.first?.body ?? "Poll ended"
        } else if container.contains(.unstableFallback)
            || container.contains(.unstableEnd)
        {
            fallbackText = try container.decode(String.self, forKey: .unstableFallback)
            let endBlock = try container.decode(
                [String: AnyCodable].self, forKey: .unstableEnd)
            guard endBlock.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .unstableEnd, in: container,
                    debugDescription: "Unstable poll end block must be empty")
            }
        } else {
            fallbackText = "Poll ended"
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(relatesTo, forKey: .relatesTo)
        try container.encode(fallbackText, forKey: .unstableFallback)
        try container.encode([String: String](), forKey: .unstableEnd)
    }

    private enum CodingKeys: String, CodingKey {
        case relatesTo = "m.relates_to"
        case stableFallback = "m.text"
        case unstableFallback = "org.matrix.msc1767.text"
        case unstableEnd = "org.matrix.msc3381.poll.end"
    }
}

/// One MSC1767 text representation: a `body` string with an optional
/// mimetype (defaulting to `text/plain` when absent).
private struct TextRepresentation: Hashable, Sendable, Codable {
    /// Representation text.
    var body: String
    /// Representation mimetype, if the sender specified one.
    var mimetype: String?

    init(body: String, mimetype: String? = "text/plain") {
        self.body = body
        self.mimetype = mimetype
    }
}

/// Whether a poll's counts are visible before it ends (MSC3381).
public enum PollKind: Hashable, Sendable {
    /// Counts update as votes arrive.
    case disclosed
    /// Counts stay hidden until the poll ends.
    case undisclosed
}

/// Poll start content: a question, its answers, and the selection rules.
/// Stable and MSC3381 unstable forms decode; encoding uses the unstable
/// form for rooms without an extensible-events room version.
public struct PollStartContent: Hashable, Sendable, Codable {
    /// One selectable answer.
    public struct Answer: Hashable, Sendable, Codable {
        /// Answer ID referenced by `PollResponseContent.answers`.
        public var id: String
        /// Answer text.
        public var text: String

        public init(id: String, text: String) {
            self.id = id
            self.text = text
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let unstableID = try container.decodeIfPresent(
                String.self, forKey: .unstableID)
            {
                id = unstableID
            } else {
                id = try container.decode(String.self, forKey: .stableID)
            }
            if let unstableText = try container.decodeIfPresent(
                String.self, forKey: .unstableText)
            {
                text = unstableText
            } else {
                let representations = try container.decode(
                    [TextRepresentation].self, forKey: .text)
                guard let stableText = representations.first?.body else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .text, in: container,
                        debugDescription: "Poll answer has no text representations")
                }
                text = stableText
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .unstableID)
            try container.encode(text, forKey: .unstableText)
        }

        private enum CodingKeys: String, CodingKey {
            case stableID = "m.id"
            case unstableID = "id"
            case text = "m.text"
            case unstableText = "org.matrix.msc1767.text"
        }
    }

    /// Question text.
    public var question: String
    /// Disclosure mode.
    public var kind: PollKind
    /// Maximum answers a voter may select (at least 1).
    public var maxSelections: Int
    /// Answers in display order (at most 20).
    public var answers: [Answer]

    public init(
        question: String, kind: PollKind = .disclosed,
        maxSelections: Int = 1, answers: [Answer] = []
    ) {
        self.question = question
        self.kind = kind
        self.maxSelections = max(1, maxSelections)
        self.answers = answers
    }

    /// Plain-text fallback for clients without poll support: the question
    /// followed by numbered answers.
    public var fallbackText: String {
        ([question] + answers.enumerated().map { "\($0.offset + 1). \($0.element.text)" })
            .joined(separator: "\n")
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let block: PollBlock
        if let unstableBlock = try container.decodeIfPresent(
            UnstableBlock.self, forKey: .unstablePoll)
        {
            _ = try container.decode(String.self, forKey: .unstableFallback)
            block = PollBlock(
                kind: unstableBlock.kind,
                maxSelections: unstableBlock.maxSelections,
                answers: unstableBlock.answers,
                question: unstableBlock.question.body)
        } else {
            let stableBlock = try container.decode(StableBlock.self, forKey: .stablePoll)
            block = PollBlock(
                kind: stableBlock.kind,
                maxSelections: stableBlock.maxSelections,
                answers: stableBlock.answers,
                question: stableBlock.question.body)
        }
        question = block.question
        kind = block.kind == "m.disclosed"
            || block.kind == "org.matrix.msc3381.poll.disclosed"
            ? .disclosed : .undisclosed
        maxSelections = max(1, block.maxSelections ?? 1)
        guard !block.answers.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Poll has no answers"))
        }
        answers = Array(block.answers.prefix(20))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(
            fallbackText, forKey: .unstableFallback)
        try container.encode(
            UnstableBlock(
                kind: kind == .undisclosed
                    ? "org.matrix.msc3381.poll.undisclosed"
                    : "org.matrix.msc3381.poll.disclosed",
                maxSelections: maxSelections,
                answers: answers,
                question: question),
            forKey: .unstablePoll)
    }

    private struct PollBlock {
        var kind: String?
        var maxSelections: Int?
        var answers: [Answer]
        var question: String
    }

    /// Stable `m.poll` block.
    private struct StableBlock: Decodable {
        var kind: String?
        var maxSelections: Int?
        var answers: [Answer]
        var question: StableText

        private enum CodingKeys: String, CodingKey {
            case kind
            case maxSelections = "max_selections"
            case answers
            case question
        }
    }

    /// MSC3381 unstable `org.matrix.msc3381.poll.start` block.
    private struct UnstableBlock: Codable {
        var kind: String?
        var maxSelections: Int?
        var answers: [Answer]
        var question: UnstableText

        init(
            kind: String, maxSelections: Int, answers: [Answer], question: String
        ) {
            self.kind = kind
            self.maxSelections = maxSelections
            self.answers = answers
            self.question = UnstableText(question)
        }

        private enum CodingKeys: String, CodingKey {
            case kind
            case maxSelections = "max_selections"
            case answers
            case question
        }
    }

    private struct UnstableText: Codable {
        var body: String

        init(_ body: String) {
            self.body = body
        }

        private enum CodingKeys: String, CodingKey {
            case body = "org.matrix.msc1767.text"
        }
    }

    /// Stable `m.text` array wrapper for the poll question.
    private struct StableText: Decodable {
        var body: String

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let representations = try container.decode(
                [TextRepresentation].self, forKey: .representations)
            guard let stableBody = representations.first?.body else {
                throw DecodingError.dataCorruptedError(
                    forKey: .representations, in: container,
                    debugDescription: "Poll question has no text representations")
            }
            body = stableBody
        }

        private enum CodingKeys: String, CodingKey {
            case representations = "m.text"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case stablePoll = "m.poll"
        case unstableFallback = "org.matrix.msc1767.text"
        case unstablePoll = "org.matrix.msc3381.poll.start"
    }
}

/// Display-ready poll state: the question and answers with vote counts,
/// the local user's selection, and whether the poll has ended.
public struct PollSummary: Hashable, Sendable {
    /// One answer with its current vote count.
    public struct Answer: Hashable, Sendable {
        /// Answer ID.
        public var id: String
        /// Answer text.
        public var text: String
        /// Distinct voters currently selecting this answer.
        public var voteCount: Int

        public init(id: String, text: String, voteCount: Int = 0) {
            self.id = id
            self.text = text
            self.voteCount = voteCount
        }
    }

    /// Question text.
    public var question: String
    /// Answers in display order.
    public var answers: [Answer]
    /// Disclosure mode.
    public var kind: PollKind
    /// Maximum answers a voter may select.
    public var maxSelections: Int
    /// Distinct voters with a non-empty selection.
    public var totalVotes: Int
    /// Answer IDs the local user currently selects.
    public var ownSelections: Set<String>
    /// Whether the poll's creator has ended it.
    public var isEnded: Bool
    /// Answers with the most votes once ended. Empty while open or when
    /// nobody voted.
    public var winningAnswerIds: Set<String>

    public init(
        question: String, answers: [Answer], kind: PollKind = .disclosed,
        maxSelections: Int = 1, totalVotes: Int = 0, ownSelections: Set<String> = [],
        isEnded: Bool = false, winningAnswerIds: Set<String> = []
    ) {
        self.question = question
        self.answers = answers
        self.kind = kind
        self.maxSelections = maxSelections
        self.totalVotes = totalVotes
        self.ownSelections = ownSelections
        self.isEnded = isEnded
        self.winningAnswerIds = winningAnswerIds
    }
}

/// `m.server_notice` content: a system message from the homeserver
/// (always sent by the server notices user). All fields but `body`
/// are optional — decode never fails on a novel or partial notice.
public struct ServerNoticeContent: Hashable, Sendable, Codable {
    /// Human-readable notice text. Always present; doubles as the
    /// fallback when the notice type is unrecognized.
    public var body: String
    /// Notice kind, e.g. `m.server_notice.usage_limit_reached`.
    public var serverNoticeType: String?
    /// Contact URI for the server administrator, when the notice
    /// carries one.
    public var adminContact: String?
    /// Resource that hit its limit (`monthly_active_user`,
    /// `media_quota_size`), for usage-limit notices.
    public var limitType: String?

    public init(
        body: String,
        serverNoticeType: String? = nil,
        adminContact: String? = nil,
        limitType: String? = nil
    ) {
        self.body = body
        self.serverNoticeType = serverNoticeType
        self.adminContact = adminContact
        self.limitType = limitType
    }

    private enum CodingKeys: String, CodingKey {
        case body
        case serverNoticeType = "server_notice_type"
        case adminContact = "admin_contact"
        case limitType = "limit_type"
    }
}

// MARK: - Markdown to Matrix HTML (formatted_body generation)

/// Generates the Matrix HTML subset from markdown for `formatted_body`.
///
/// Block constructs: paragraphs, headings, bullet and ordered lists,
/// block quotes, fenced code blocks, and thematic breaks. Inline
/// constructs: bold, italic, strikethrough, inline code, and links.
///
/// Literal text — including anything that looks like inline HTML — is
/// HTML-escaped, and bare URLs are not autolinked; compose links with
/// explicit markdown `[text](url)` syntax. Nested lists render as
/// sibling list items.
public enum MatrixHTMLGenerator {
    /// HTML-escapes literal text.
    static func escape(_ text: String) -> String {
        text.replacing("&", with: "&amp;")
            .replacing("<", with: "&lt;")
            .replacing(">", with: "&gt;")
            .replacing("\"", with: "&quot;")
    }

    /// Converts markdown to the Matrix HTML subset. Unparseable input is
    /// escaped verbatim.
    public static func html(fromMarkdown markdown: String) -> String {
        let attributed: AttributedString
        do {
            attributed = try AttributedString(
                markdown: markdown, options: .init(interpretedSyntax: .full))
        } catch {
            return escape(markdown)
        }
        guard !attributed.runs.isEmpty else { return "" }
        return renderBlocks(blocks(in: attributed))
    }

    // MARK: - Block splitting

    /// Normalized block kind (associated values lifted out separately).
    private enum BlockKind: Hashable {
        case paragraph
        case header
        case listItem
        case orderedList
        case unorderedList
        case codeBlock
        case blockQuote
        case thematicBreak
        case other
    }

    /// One presentation-intent component: its kind, the identity shared
    /// by all runs of its block, and kind-specific payloads.
    private struct BlockComponent {
        var kind: BlockKind
        var identity: Int
        var level: Int?
        var ordinal: Int?
        var languageHint: String?
    }

    /// One styled run of the parsed markdown.
    private struct SourceRun {
        var text: String
        var components: [BlockComponent]
        var inline: InlinePresentationIntent
        var link: URL?
    }

    private static func blockComponent(
        from component: PresentationIntent.IntentType
    ) -> BlockComponent {
        switch component.kind {
        case .paragraph:
            return BlockComponent(
                kind: .paragraph, identity: component.identity, level: nil,
                ordinal: nil, languageHint: nil)
        case .header(let level):
            return BlockComponent(
                kind: .header, identity: component.identity, level: level,
                ordinal: nil, languageHint: nil)
        case .listItem(let ordinal):
            return BlockComponent(
                kind: .listItem, identity: component.identity, level: nil,
                ordinal: ordinal, languageHint: nil)
        case .orderedList:
            return BlockComponent(
                kind: .orderedList, identity: component.identity, level: nil,
                ordinal: nil, languageHint: nil)
        case .unorderedList:
            return BlockComponent(
                kind: .unorderedList, identity: component.identity, level: nil,
                ordinal: nil, languageHint: nil)
        case .codeBlock(let languageHint):
            return BlockComponent(
                kind: .codeBlock, identity: component.identity, level: nil,
                ordinal: nil, languageHint: languageHint)
        case .blockQuote:
            return BlockComponent(
                kind: .blockQuote, identity: component.identity, level: nil,
                ordinal: nil, languageHint: nil)
        case .thematicBreak:
            return BlockComponent(
                kind: .thematicBreak, identity: component.identity, level: nil,
                ordinal: nil, languageHint: nil)
        case .table, .tableHeaderRow, .tableRow, .tableCell:
            return BlockComponent(
                kind: .other, identity: component.identity, level: nil,
                ordinal: nil, languageHint: nil)
        @unknown default:
            return BlockComponent(
                kind: .other, identity: component.identity, level: nil,
                ordinal: nil, languageHint: nil)
        }
    }

    /// Splits runs into blocks. Runs belonging to one block share the same
    /// presentation-intent component identities; a change marks a boundary.
    private static func blocks(in attributed: AttributedString) -> [[SourceRun]] {
        var current: [SourceRun] = []
        var blocks: [[SourceRun]] = []
        var currentIdentities: [Int] = []

        for run in attributed.runs {
            let sourceRun = SourceRun(
                text: String(attributed[run.range].characters),
                components: (run.presentationIntent?.components ?? []).map(
                    blockComponent(from:)),
                inline: run.inlinePresentationIntent ?? [],
                link: run.link)
            let identities = sourceRun.components.map(\.identity)
            if !current.isEmpty && identities != currentIdentities {
                blocks.append(current)
                current = []
            }
            if current.isEmpty { currentIdentities = identities }
            current.append(sourceRun)
        }
        if !current.isEmpty { blocks.append(current) }
        return blocks
    }

    // MARK: - Block rendering

    private static func renderBlocks(_ blocks: [[SourceRun]]) -> String {
        var output: [String] = []
        var index = 0
        while index < blocks.count {
            let block = blocks[index]
            let components = block.first?.components ?? []
            let kinds = Set(components.map(\.kind))

            if kinds.contains(.codeBlock) {
                output.append(renderCodeBlock(block, components: components))
                index += 1
            } else if kinds.contains(.thematicBreak) {
                output.append("<hr />")
                index += 1
            } else if kinds.contains(.listItem) {
                let (list, next) = renderList(blocks, from: index)
                output.append(list)
                index = next
            } else if kinds.contains(.blockQuote) {
                let (quote, next) = renderQuote(blocks, from: index)
                output.append(quote)
                index = next
            } else if kinds.contains(.header) {
                let level = min(
                    max(components.compactMap(\.level).first ?? 1, 1), 6)
                output.append("<h\(level)>\(renderInline(block))</h\(level)>")
                index += 1
            } else {
                output.append("<p>\(renderInline(block))</p>")
                index += 1
            }
        }
        return output.joined(separator: "\n")
    }

    private static func renderCodeBlock(
        _ block: [SourceRun], components: [BlockComponent]
    ) -> String {
        var code = "<pre><code"
        if let hint = components.compactMap(\.languageHint).first {
            code += " class=\"language-\(escape(hint))\""
        }
        code += ">\(escape(block.map(\.text).joined()))</code></pre>"
        return code
    }

    /// Renders consecutive `listItem` blocks sharing one list container
    /// identity as a single `<ul>`/`<ol>`.
    private static func renderList(
        _ blocks: [[SourceRun]], from start: Int
    ) -> (String, Int) {
        let firstComponents = blocks[start].first?.components ?? []
        let ordered = Set(firstComponents.map(\.kind)).contains(.orderedList)
        let containerIdentity = firstComponents.last?.identity

        var items: [String] = []
        var index = start
        while index < blocks.count {
            let components = blocks[index].first?.components ?? []
            guard Set(components.map(\.kind)).contains(.listItem),
                components.last?.identity == containerIdentity
            else { break }
            items.append("<li>\(renderInline(blocks[index]))</li>")
            index += 1
        }

        let tag = ordered ? "ol" : "ul"
        var openTag = "<\(tag)"
        if ordered, let ordinal = firstComponents.compactMap(\.ordinal).first,
            ordinal > 1
        {
            openTag += " start=\"\(ordinal)\""
        }
        return ("\(openTag)>\n\(items.joined(separator: "\n"))\n</\(tag)>", index)
    }

    /// Renders consecutive blocks sharing a `blockQuote` container identity
    /// as a single `<blockquote>`.
    private static func renderQuote(
        _ blocks: [[SourceRun]], from start: Int
    ) -> (String, Int) {
        let quoteIdentity = blocks[start].first?.components.last?.identity
        var inner: [[SourceRun]] = []
        var index = start
        while index < blocks.count {
            let components = blocks[index].first?.components ?? []
            guard Set(components.map(\.kind)).contains(.blockQuote),
                components.last?.identity == quoteIdentity
            else { break }
            inner.append(
                blocks[index].map { run in
                    var run = run
                    run.components = .init(run.components.dropLast())
                    return run
                })
            index += 1
        }
        return ("<blockquote>\n\(renderBlocks(inner))\n</blockquote>", index)
    }

    // MARK: - Inline rendering

    private static func renderInline(_ runs: [SourceRun]) -> String {
        runs.map(renderRun).joined()
    }

    private static func renderRun(_ run: SourceRun) -> String {
        if run.inline.contains(.softBreak) && run.link == nil {
            return "<br />"
        }

        if run.inline.contains(.code) {
            return "<code>\(escape(run.text))</code>"
        }

        var text = escape(run.text)
        if run.inline.contains(.strikethrough) { text = "<del>\(text)</del>" }
        if run.inline.contains(.emphasized) { text = "<em>\(text)</em>" }
        if run.inline.contains(.stronglyEmphasized) {
            text = "<strong>\(text)</strong>"
        }
        if let link = run.link {
            text = "<a href=\"\(escape(link.absoluteString))\">\(text)</a>"
        }
        return text
    }
}
