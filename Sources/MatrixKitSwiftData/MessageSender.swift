#if canImport(SwiftData)
import Foundation
import MatrixKit
import OSLog
import SwiftData

private enum UnstablePollEventType {
    static let start = "org.matrix.msc3381.poll.start"
    static let response = "org.matrix.msc3381.poll.response"
    static let end = "org.matrix.msc3381.poll.end"
}

private nonisolated let messageSendSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "MessageSend")
/// Store-backed room sends: local echoes, encrypted/plaintext dispatch,
/// reactions, edits, redacts, pins, and read markers.
///
/// Ports the retired per-room send surface onto the normalized store:
/// every send stages a local echo through the writer (confirmed by sync
/// via the shared transaction ID, failed locally on transport errors),
/// and encrypted rooms transparently share the Megolm session before
/// sending ciphertext. Construct from a client's namespace actors plus
/// the store writer/reader; the caller owns every lifecycle (including
/// the writer's local user). All work runs on this actor, never on the
/// caller — sends never block UI.
public actor MessageSender {
    private let messages: MessageClient
    private let media: MediaClient
    private let rooms: RoomClient
    private let roomState: RoomStateClient
    private let accountData: AccountDataClient
    private let roomCrypto: RoomCrypto
    private let writer: MatrixStoreWriter
    private let reader: MatrixStoreReader
    private var localUser: UserId?
    private var ownDeviceId: DeviceId?

    public init(
        messages: MessageClient,
        media: MediaClient,
        rooms: RoomClient,
        roomState: RoomStateClient,
        accountData: AccountDataClient,
        roomCrypto: RoomCrypto,
        writer: MatrixStoreWriter,
        reader: MatrixStoreReader,
        localUser: UserId? = nil,
        ownDeviceId: DeviceId? = nil
    ) {
        self.messages = messages
        self.media = media
        self.rooms = rooms
        self.roomState = roomState
        self.accountData = accountData
        self.roomCrypto = roomCrypto
        self.writer = writer
        self.reader = reader
        self.localUser = localUser
        self.ownDeviceId = ownDeviceId
    }

    /// Adopt the sending identity (receipt filtering, own-message
    /// exclusion, key sharing).
    public func setLocalUser(_ userId: UserId?, ownDeviceId: DeviceId? = nil) {
        localUser = userId
        self.ownDeviceId = ownDeviceId
    }

    /// Whether a room is encrypted (stored flag; unknown rooms read as
    /// plaintext). One indexed row fetch per send — sends are
    /// user-paced, never per-tick.
    private func isEncrypted(_ roomId: RoomId) -> Bool {
        (try? reader.roomDetail(roomId))?.isEncrypted ?? false
    }

    /// Prepare the room's Megolm session for a send (rotate if due,
    /// share with joined members who lack it), skipping only our
    /// current device.
    private func ensureShared(_ roomId: RoomId) async throws(MatrixError) {
        let members = try await rooms.joinedMembers(roomId)
        try await roomCrypto.ensureShared(
            roomId: roomId, users: Array(members.keys),
            excludingDevice: ownDeviceId)
    }

    // MARK: - Text

    /// Send markdown text with a local echo. `msgtype` selects the
    /// message type (`.emote` for `/me` actions). Transport failures mark
    /// the echo failed instead of throwing, and sync confirms the echo
    /// when the server echoes the transaction ID back. Returns the echo
    /// event ID, or nil when logged out.
    /// `onEchoStaged` fires after the local store write and before transport.
    @discardableResult
    public func sendText(
        _ roomId: RoomId, _ body: String,
        relatesTo: RelatesTo? = nil, mentions: Mentions? = nil,
        msgtype: MessageType = .text,
        transactionId: TransactionId = .random(),
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async -> EventId? {
        await sendText(
            roomId,
            content: .markdown(
                body, relatesTo: relatesTo, mentions: mentions, msgtype: msgtype),
            transactionId: transactionId, onEchoStaged: onEchoStaged)
    }

    /// Send prepared text content with the same local echo and encryption path as Markdown.
    @discardableResult
    public func sendText(
        _ roomId: RoomId, content: MessageContent,
        transactionId: TransactionId = .random(),
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async -> EventId? {
        guard let localUser else { return nil }
        let echo = stagedEcho(
            roomId: roomId, sender: localUser,
            type: EventType.roomMessage.rawValue, content: content,
            transactionId: transactionId)
        let echoState = messageSendSignposter.beginInterval(
            "stageTextEcho", id: messageSendSignposter.makeSignpostID())
        try? await writer.stageEcho(echo, roomId: roomId, transactionId: transactionId)
        messageSendSignposter.endInterval("stageTextEcho", echoState)
        onEchoStaged?()

        let encryptionState = messageSendSignposter.beginInterval(
            "readRoomEncryptionState", id: messageSendSignposter.makeSignpostID())
        let encrypted = isEncrypted(roomId)
        messageSendSignposter.endInterval("readRoomEncryptionState", encryptionState)

        do {
            try await sendTextContent(
                roomId, content: content, encrypted: encrypted,
                transactionId: transactionId)
        } catch {
            try? await writer.failEcho(
                transactionId: transactionId, reason: error.localizedDescription)
        }
        return echo.eventId
    }

    /// Reply to an event (rich reply with fallback). Encrypted rooms
    /// encrypt the reply. Replies carry no local echo.
    @discardableResult
    public func reply(
        _ roomId: RoomId, to eventId: EventId, body: String,
        mentions: Mentions? = nil, transactionId: TransactionId = .random()
    ) async throws(MatrixError) -> EventId {
        let encryptionState = messageSendSignposter.beginInterval(
            "readRoomEncryptionState", id: messageSendSignposter.makeSignpostID())
        let encrypted = isEncrypted(roomId)
        messageSendSignposter.endInterval("readRoomEncryptionState", encryptionState)

        let transportState = messageSendSignposter.beginInterval(
            "sendReplyTransport", id: messageSendSignposter.makeSignpostID(),
            "encrypted \(encrypted)")
        defer { messageSendSignposter.endInterval("sendReplyTransport", transportState) }
        if encrypted {
            try await ensureShared(roomId)
            return try await roomCrypto.sendEncryptedContent(
                roomId,
                MessageContent.markdown(
                    body, relatesTo: .reply(to: eventId), mentions: mentions),
                deviceId: ownDeviceId, transactionId: transactionId)
        }
        return try await messages.reply(
            roomId, to: eventId, body: body, mentions: mentions,
            transactionId: transactionId)
    }

    /// Reply inside a thread (`m.thread` rooted at `root`, with an
    /// `m.in_reply_to` fallback to the direct parent). No local echo.
    @discardableResult
    public func threadReply(
        _ roomId: RoomId, root: EventId, parent: EventId? = nil, body: String,
        mentions: Mentions? = nil, transactionId: TransactionId = .random()
    ) async throws(MatrixError) -> EventId {
        if isEncrypted(roomId) {
            try await ensureShared(roomId)
            return try await roomCrypto.sendEncryptedContent(
                roomId,
                MessageContent.markdown(
                    body, relatesTo: .thread(root: root, replyTo: parent),
                    mentions: mentions),
                deviceId: ownDeviceId, transactionId: transactionId)
        }
        return try await messages.threadReply(
            roomId, root: root, parent: parent, body: body,
            mentions: mentions, transactionId: transactionId)
    }

    /// Edit a message (`m.replace` relation + `m.new_content`).
    @discardableResult
    public func edit(
        _ roomId: RoomId, eventId: EventId, newBody: String,
        mentions: Mentions? = nil,
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async throws(MatrixError) -> EventId {
        try await edit(
            roomId, eventId: eventId,
            content: .markdown(newBody, mentions: mentions),
            onEchoStaged: onEchoStaged)
    }

    /// Edit with prepared content, retaining the original reply/thread relation.
    @discardableResult
    public func edit(
        _ roomId: RoomId, eventId: EventId, content: MessageContent,
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async throws(MatrixError) -> EventId {
        if eventId.value.hasPrefix("local:") {
            guard let localUser else { throw .notAuthenticated }
            guard let original = try? reader.event(eventId),
                  original.roomId == roomId,
                  original.sender == localUser,
                  let oldContent = original.messageContent,
                  oldContent.msgtype == .text
            else {
                throw .invalidIdentifier("Not an editable local text echo: \(eventId.value)")
            }

            let transactionId = TransactionId.random()
            var content = content
            content.relatesTo = oldContent.relatesTo
            let echo = stagedEcho(
                roomId: roomId, sender: localUser,
                type: EventType.roomMessage.rawValue, content: content,
                transactionId: transactionId)
            let replaced: Bool
            do {
                replaced = try await writer.replaceFailedEcho(
                    eventId: eventId, with: echo,
                    roomId: roomId, transactionId: transactionId)
            } catch {
                throw .storeError(error.localizedDescription)
            }
            guard replaced else {
                throw .invalidIdentifier("Local echo is not a failed, unsent message: \(eventId.value)")
            }
            onEchoStaged?()

            let encrypted = isEncrypted(roomId)
            do {
                try await sendTextContent(
                    roomId, content: content, encrypted: encrypted,
                    transactionId: transactionId)
            } catch {
                try? await writer.failEcho(
                    transactionId: transactionId, reason: error.localizedDescription)
                throw error
            }
            return echo.eventId
        }

        guard eventId.value.hasPrefix("$") else {
            throw .invalidIdentifier("Not a server event ID: \(eventId.value)")
        }
        let relatesTo: RelatesTo?
        do {
            relatesTo = try reader.event(eventId)?.messageContent?.relatesTo
        } catch {
            throw .storeError(error.localizedDescription)
        }
        var content = content
        content.relatesTo = relatesTo
        if isEncrypted(roomId) {
            try await ensureShared(roomId)
            return try await roomCrypto.sendEncryptedContent(
                roomId,
                EditContent(
                    msgtype: content.msgtype, body: " * \(content.body)", newContent: content,
                    relatesTo: .edit(of: eventId)),
                deviceId: ownDeviceId)
        }
        return try await messages.edit(roomId, eventId: eventId, content: content)
    }

    // MARK: - Attachments

    /// Send a file attachment with local echo. Encrypted rooms upload
    /// AES-CTR ciphertext with a `file` dict; plaintext rooms upload
    /// directly (server thumbnails apply). Returns the echo event ID,
    /// or nil when logged out.
    ///
    /// When `onProgress` is set, it receives the overall upload fraction
    /// (0 to 1): one phase for plaintext rooms, file + thumbnail phases
    /// weighted by byte size for encrypted rooms.
    ///
    /// `onEchoStaged` fires once the local echo is persisted, before the
    /// upload begins. Callers with no sync-driven refresh for local-only
    /// store mutations (e.g. a revision counter keyed off sync deltas)
    /// need this to make the pending bubble appear immediately rather
    /// than only once the real event arrives after the upload finishes.
    ///
    /// `onFailure` receives the error that marked the echo failed, so
    /// callers can react to specific causes (e.g. `M_TOO_LARGE`).
    @discardableResult
    public func sendAttachment(
        _ roomId: RoomId,
        data: Data, filename: String, mimeType: String,
        caption: String? = nil,
        width: Int? = nil, height: Int? = nil, duration: Int? = nil,
        isAnimated: Bool? = nil,
        thumbnailData: Data? = nil, thumbnailMimeType: String? = nil,
        inReplyTo: EventId? = nil,
        onEchoStaged: (@Sendable () -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onFailure: (@Sendable (any Error) -> Void)? = nil
    ) async -> EventId? {
        guard let localUser else { return nil }
        let transactionId = TransactionId.random()
        let msgtype: MessageType =
            if mimeType.hasPrefix("image/") { .image }
            else if mimeType.hasPrefix("video/") { .video }
            else if mimeType.hasPrefix("audio/") { .audio }
            else { .file }
        let info = MediaInfo(
            mimeType: mimeType, size: data.count,
            width: width, height: height, duration: duration, isAnimated: isAnimated)
        let echo = stagedEcho(
            roomId: roomId, sender: localUser,
            type: EventType.roomMessage.rawValue,
            content: MessageContent(
                msgtype: msgtype, body: caption ?? filename,
                filename: filename, info: info),
            transactionId: transactionId)
        try? await writer.stageEcho(echo, roomId: roomId, transactionId: transactionId)
        onEchoStaged?()
        do {
            if isEncrypted(roomId) {
                let total = data.count + (thumbnailData?.count ?? 0)
                let fileShare = total > 0 ? Double(data.count) / Double(total) : 1
                let file = try await media.uploadEncrypted(
                    data, mimeType: mimeType, filename: filename
                ) { fraction in
                    onProgress?(fraction * fileShare)
                }
                var encryptedInfo = info
                if let thumbnailData {
                    encryptedInfo.thumbnailFile = try await media.uploadEncrypted(
                        thumbnailData,
                        mimeType: thumbnailMimeType ?? "image/png",
                        filename: "\(filename)-thumbnail"
                    ) { fraction in
                        onProgress?(fileShare + fraction * (1 - fileShare))
                    }
                    encryptedInfo.thumbnailUrl = nil
                }
                try await ensureShared(roomId)
                _ = try await roomCrypto.sendEncryptedContent(
                    roomId,
                    MessageContent(
                        msgtype: msgtype, body: caption ?? filename,
                        filename: filename,
                        relatesTo: inReplyTo.map(RelatesTo.reply(to:)),
                        file: file, info: encryptedInfo),
                    deviceId: ownDeviceId, transactionId: transactionId)
            } else {
                let mxc = try await media.upload(
                    data, mimeType: mimeType, filename: filename,
                    onProgress: onProgress)
                _ = try await messages.send(
                    roomId,
                    content: MessageContent(
                        msgtype: msgtype, body: caption ?? filename,
                        filename: filename,
                        relatesTo: inReplyTo.map(RelatesTo.reply(to:)),
                        url: mxc.value, info: info),
                    transactionId: transactionId)
            }
        } catch {
            try? await writer.failEcho(
                transactionId: transactionId, reason: error.localizedDescription)
            onFailure?(error)
        }
        return echo.eventId
    }

    // MARK: - Stickers

    /// Send an `m.sticker` event with a local echo. Encrypted rooms share
    /// the Megolm session and send the sticker as ciphertext; the image
    /// itself is referenced by its existing `mxc://` URI, so nothing is
    /// uploaded. Transport failures mark the echo failed instead of
    /// throwing. Returns the echo event ID, or nil when logged out.
    /// `onEchoStaged` fires after the local store write and before transport.
    @discardableResult
    public func sendSticker(
        _ roomId: RoomId, _ content: StickerContent,
        transactionId: TransactionId = .random(),
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async -> EventId? {
        guard let localUser else { return nil }
        let echo = stagedEcho(
            roomId: roomId, sender: localUser,
            type: EventType.sticker.rawValue, content: content,
            transactionId: transactionId)
        try? await writer.stageEcho(echo, roomId: roomId, transactionId: transactionId)
        onEchoStaged?()
        do {
            if isEncrypted(roomId) {
                try await ensureShared(roomId)
                _ = try await roomCrypto.sendEncryptedContent(
                    roomId, content, eventType: EventType.sticker.rawValue,
                    deviceId: ownDeviceId, transactionId: transactionId)
            } else {
                _ = try await messages.sendEvent(
                    roomId, eventType: EventType.sticker.rawValue,
                    content: content, transactionId: transactionId)
            }
        } catch {
            try? await writer.failEcho(
                transactionId: transactionId, reason: error.localizedDescription)
        }
        return echo.eventId
    }

    // MARK: - Galleries

    /// One attachment of a gallery send.
    public struct GalleryUpload: Sendable {
        public var data: Data
        public var filename: String
        public var mimeType: String
        /// Per-item caption; becomes the item's `body` when set.
        public var caption: String?
        public var width: Int?
        public var height: Int?
        public var duration: Int?
        /// Whether an image is animated; nil when it couldn't be determined.
        public var isAnimated: Bool?
        public var thumbnailData: Data?
        public var thumbnailMimeType: String?

        public init(
            data: Data, filename: String, mimeType: String,
            caption: String? = nil,
            width: Int? = nil, height: Int? = nil, duration: Int? = nil,
            isAnimated: Bool? = nil,
            thumbnailData: Data? = nil, thumbnailMimeType: String? = nil
        ) {
            self.data = data
            self.filename = filename
            self.mimeType = mimeType
            self.caption = caption
            self.width = width
            self.height = height
            self.duration = duration
            self.isAnimated = isAnimated
            self.thumbnailData = thumbnailData
            self.thumbnailMimeType = thumbnailMimeType
        }

        var itemtype: MessageType {
            if mimeType.hasPrefix("image/") { .image }
            else if mimeType.hasPrefix("video/") { .video }
            else if mimeType.hasPrefix("audio/") { .audio }
            else { .file }
        }

        var info: MediaInfo {
            MediaInfo(
                mimeType: mimeType, size: data.count,
                width: width, height: height, duration: duration, isAnimated: isAnimated)
        }

        /// The item as staged in the local echo: no url or file yet.
        var echoItem: GalleryItem {
            GalleryItem(
                itemtype: itemtype, body: caption ?? filename,
                filename: filename, info: info)
        }
    }

    /// Send several attachments as one gallery message (MSC4274), with a
    /// local echo staged before any upload. Uploads run in order; if any
    /// fails, the echo is marked failed and nothing is sent.
    ///
    /// `onProgress` receives the overall fraction (0 to 1), weighted by
    /// the bytes of every file and thumbnail. `onEchoStaged` and
    /// `onFailure` behave as in ``sendAttachment(_:data:filename:mimeType:caption:width:height:duration:thumbnailData:thumbnailMimeType:inReplyTo:onEchoStaged:onProgress:onFailure:)``.
    @discardableResult
    public func sendGallery(
        _ roomId: RoomId,
        items: [GalleryUpload],
        caption: String,
        formattedCaption: String? = nil,
        mentions: Mentions? = nil,
        inReplyTo: EventId? = nil,
        onEchoStaged: (@Sendable () -> Void)? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onFailure: (@Sendable (any Error) -> Void)? = nil
    ) async -> EventId? {
        guard let localUser, !items.isEmpty else { return nil }
        let transactionId = TransactionId.random()
        let echo = stagedEcho(
            roomId: roomId, sender: localUser,
            type: EventType.roomMessage.rawValue,
            content: MessageContent(
                msgtype: .gallery, body: caption,
                formattedBody: formattedCaption,
                format: formattedCaption == nil ? nil : "org.matrix.custom.html",
                relatesTo: inReplyTo.map(RelatesTo.reply(to:)),
                mentions: mentions,
                itemtypes: items.map(\.echoItem)),
            transactionId: transactionId)
        try? await writer.stageEcho(echo, roomId: roomId, transactionId: transactionId)
        onEchoStaged?()
        do {
            let encrypted = isEncrypted(roomId)
            let total = max(
                items.reduce(0) { $0 + $1.data.count + ($1.thumbnailData?.count ?? 0) }, 1)
            var uploaded = 0
            var uploadedItems: [GalleryItem] = []
            for item in items {
                // Progress within this item's bytes maps onto the overall fraction.
                let base = uploaded
                let itemBytes = item.data.count + (item.thumbnailData?.count ?? 0)
                let report: @Sendable (Double) -> Void = { fraction in
                    onProgress?((Double(base) + fraction * Double(itemBytes)) / Double(total))
                }
                var galleryItem = GalleryItem(
                    itemtype: item.itemtype, body: item.caption ?? item.filename,
                    filename: item.filename, info: item.info)
                if encrypted {
                    let fileShare = itemBytes > 0 ? Double(item.data.count) / Double(itemBytes) : 1
                    galleryItem.file = try await media.uploadEncrypted(
                        item.data, mimeType: item.mimeType, filename: item.filename
                    ) { report($0 * fileShare) }
                    if let thumbnailData = item.thumbnailData {
                        galleryItem.info?.thumbnailFile = try await media.uploadEncrypted(
                            thumbnailData,
                            mimeType: item.thumbnailMimeType ?? "image/png",
                            filename: "\(item.filename)-thumbnail"
                        ) { report(fileShare + $0 * (1 - fileShare)) }
                    }
                } else {
                    let mxc = try await media.upload(
                        item.data, mimeType: item.mimeType, filename: item.filename,
                        onProgress: report)
                    galleryItem.url = mxc.value
                }
                uploaded += itemBytes
                uploadedItems.append(galleryItem)
            }
            let content = MessageContent(
                msgtype: .gallery, body: caption,
                formattedBody: formattedCaption,
                format: formattedCaption == nil ? nil : "org.matrix.custom.html",
                relatesTo: inReplyTo.map(RelatesTo.reply(to:)),
                mentions: mentions,
                itemtypes: uploadedItems)
            if encrypted {
                try await ensureShared(roomId)
                _ = try await roomCrypto.sendEncryptedContent(
                    roomId, content, deviceId: ownDeviceId, transactionId: transactionId)
            } else {
                _ = try await messages.send(
                    roomId, content: content, transactionId: transactionId)
            }
        } catch {
            try? await writer.failEcho(
                transactionId: transactionId, reason: error.localizedDescription)
            onFailure?(error)
        }
        return echo.eventId
    }

    // MARK: - Reactions

    /// React with an emoji key (`m.reaction`).
    @discardableResult
    public func react(
        _ roomId: RoomId, to eventId: EventId, key: String,
        transactionId: TransactionId = .random()
    ) async throws(MatrixError) -> EventId {
        try await messages.react(
            roomId, to: eventId, key: key, transactionId: transactionId)
    }

    /// Toggle an emoji reaction with optimistic UI: the badge updates
    /// immediately (staged echo on add, redaction on remove) and sync
    /// confirms it in the background. Transport failures roll the
    /// staged change back; nothing throws.
    /// `onEchoStaged` fires after the local store write and before transport.
    public func toggleReaction(
        _ roomId: RoomId, target: EventId, key: String,
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async {
        guard let localUser else { return }
        if let existing = await storedOwnReactionEvent(
            roomId: roomId, target: target, key: key, sender: localUser)
        {
            await removeReaction(roomId, existing: existing)
            return
        }
        // Stage before the server lookup so the badge appears at once.
        let transactionId = TransactionId.random()
        let echo = stagedEcho(
            roomId: roomId, sender: localUser,
            type: EventType.reaction.rawValue,
            content: ReactionContent.reaction(to: target, key: key),
            transactionId: transactionId)
        try? await writer.stageEcho(echo, roomId: roomId, transactionId: transactionId)
        onEchoStaged?()
        if let existing = await remoteOwnReactionEvent(
            roomId: roomId, target: target, key: key, sender: localUser)
        {
            // The reaction predates the stored window: swap the optimistic
            // add for a removal.
            _ = try? await writer.cancelEcho(transactionId: transactionId)
            await removeReaction(roomId, existing: existing)
            return
        }
        // A second toggle during the lookup already cancelled the echo.
        guard await writer.echoTransactionId(for: echo.eventId) != nil else { return }
        do {
            try await messages.react(
                roomId, to: target, key: key, transactionId: transactionId)
        } catch {
            // Send failed: drop the staged badge rather than leaving a
            // zombie reaction no sync will ever confirm.
            _ = try? await writer.cancelEcho(transactionId: transactionId)
        }
    }

    /// Removes an existing own reaction: an unconfirmed echo is dropped
    /// (suppressing its in-flight confirmation so no zombie badge arrives
    /// later), a confirmed event is redacted.
    private func removeReaction(_ roomId: RoomId, existing: EventId) async {
        if let transactionId = await writer.echoTransactionId(for: existing) {
            _ = try? await writer.cancelEcho(transactionId: transactionId)
            await writer.suppressTransaction(transactionId)
            return
        }
        _ = try? await messages.redact(roomId, eventId: existing)
    }

    /// The local user's reaction event for a target+key in the store:
    /// staged echoes still awaiting confirmation first (the rendered
    /// window may omit them), then stored events.
    private func storedOwnReactionEvent(
        roomId: RoomId, target: EventId, key: String, sender: UserId
    ) async -> EventId? {
        guard let stored = try? await writer.storedReactions(roomId: roomId, sender: sender) else {
            return nil
        }
        return stored.reactionEvent(target: target, key: key, sender: sender)
    }

    /// The local user's reaction event for a target+key according to the
    /// server, for reactions older than the stored events.
    private func remoteOwnReactionEvent(
        roomId: RoomId, target: EventId, key: String, sender: UserId
    ) async -> EventId? {
        guard
            let relations = try? await messages.relations(
                roomId, eventId: target, relType: "m.annotation",
                eventType: "m.reaction")
        else { return nil }
        return relations.chunk.reactionEvent(
            target: target, key: key, sender: sender)
    }

    // MARK: - Polls

    /// Start a poll (`org.matrix.msc3381.poll.start`) with a local echo:
    /// the poll card appears immediately and sync confirms it via the
    /// shared transaction ID. Encrypted rooms encrypt the event. A
    /// transport failure marks the echo failed instead of throwing.
    /// Returns the echo event ID, or nil when logged out.
    /// `onEchoStaged` fires after the local store write and before transport.
    @discardableResult
    public func startPoll(
        _ roomId: RoomId, content: PollStartContent,
        transactionId: TransactionId = .random(),
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async -> EventId? {
        guard let localUser else { return nil }
        let echo = stagedEcho(
            roomId: roomId, sender: localUser,
            type: UnstablePollEventType.start, content: content,
            transactionId: transactionId)
        try? await writer.stageEcho(echo, roomId: roomId, transactionId: transactionId)
        onEchoStaged?()
        do {
            if isEncrypted(roomId) {
                try await ensureShared(roomId)
                try await roomCrypto.sendEncryptedContent(
                    roomId, content, eventType: UnstablePollEventType.start,
                    deviceId: ownDeviceId, transactionId: transactionId)
            } else {
                try await messages.sendEvent(
                    roomId, eventType: UnstablePollEventType.start,
                    content: content, transactionId: transactionId)
            }
        } catch {
            try? await writer.failEcho(
                transactionId: transactionId, reason: error.localizedDescription)
        }
        return echo.eventId
    }

    /// Cast, change, or retract (`answers: []`) a vote on a poll
    /// (`org.matrix.msc3381.poll.response`), with optimistic UI: the staged
    /// echo counts immediately and sync confirms it. Encrypted rooms
    /// encrypt the response. Transport failures cancel the echo; nothing
    /// throws.
    /// `onEchoStaged` fires after the local store write and before transport.
    public func vote(
        _ roomId: RoomId, poll: EventId, answers: [String],
        onEchoStaged: (@Sendable () -> Void)? = nil
    ) async {
        guard let localUser else { return }
        let transactionId = TransactionId.random()
        let content = PollResponseContent(
            relatesTo: RelatesTo(eventId: poll, relType: .reference), answers: answers)
        let echo = stagedEcho(
            roomId: roomId, sender: localUser,
            type: UnstablePollEventType.response, content: content,
            transactionId: transactionId)
        try? await writer.stageEcho(echo, roomId: roomId, transactionId: transactionId)
        onEchoStaged?()
        do {
            if isEncrypted(roomId) {
                try await ensureShared(roomId)
                try await roomCrypto.sendEncryptedContent(
                    roomId, content, eventType: UnstablePollEventType.response,
                    deviceId: ownDeviceId, transactionId: transactionId)
            } else {
                try await messages.sendEvent(
                    roomId, eventType: UnstablePollEventType.response,
                    content: content, transactionId: transactionId)
            }
        } catch {
            _ = try? await writer.cancelEcho(transactionId: transactionId)
        }
    }

    /// End a poll (`org.matrix.msc3381.poll.end`). Only the poll creator's
    /// end takes effect.
    public func endPoll(
        _ roomId: RoomId, poll: EventId
    ) async throws(MatrixError) {
        let content = PollEndContent(
            relatesTo: RelatesTo(eventId: poll, relType: .reference))
        if isEncrypted(roomId) {
            try await ensureShared(roomId)
            try await roomCrypto.sendEncryptedContent(
                roomId, content, eventType: UnstablePollEventType.end,
                deviceId: ownDeviceId)
        } else {
            try await messages.sendEvent(
                roomId, eventType: UnstablePollEventType.end, content: content)
        }
    }

    // MARK: - Redaction

    /// Redact an event. Local echoes (pending or failed) are removed from
    /// the store instead of redacted on the server.
    @discardableResult
    public func redact(
        _ roomId: RoomId, eventId: EventId, reason: String? = nil,
        transactionId: TransactionId = .random()
    ) async throws(MatrixError) -> EventId {
        if let transactionId = await writer.echoTransactionId(for: eventId),
           (try? await writer.cancelEcho(transactionId: transactionId)) == true
        {
            return eventId
        }
        // Failed or relaunched echoes have no staged transaction but are
        // still local-only rows.
        if eventId.value.hasPrefix("local:"),
           (try? await writer.discardLocalEcho(eventId: eventId)) == true
        {
            return eventId
        }
        return try await messages.redact(
            roomId, eventId: eventId, reason: reason,
            transactionId: transactionId)
    }

    // MARK: - Pins

    /// Pin an event (adds to `m.room.pinned_events`, read-modify-write).
    public func pin(
        _ roomId: RoomId, eventId: EventId
    ) async throws(MatrixError) {
        var pinned = (try? reader.roomDetail(roomId))?.pinnedEventIds ?? []
        if !pinned.contains(eventId.value) {
            pinned.append(eventId.value)
        }
        _ = try await roomState.sendStateEvent(
            roomId, type: EventType.roomPinnedEvents.rawValue,
            content: ["pinned": .array(pinned.map(AnyCodable.string))])
    }

    /// Unpin an event.
    public func unpin(
        _ roomId: RoomId, eventId: EventId
    ) async throws(MatrixError) {
        let pinned = ((try? reader.roomDetail(roomId))?.pinnedEventIds ?? [])
            .filter { $0 != eventId.value }
        _ = try await roomState.sendStateEvent(
            roomId, type: EventType.roomPinnedEvents.rawValue,
            content: ["pinned": .array(pinned.map(AnyCodable.string))])
    }

    // MARK: - Read markers

    /// Advance the fully-read marker (synced across devices), adopting
    /// it locally so unread dividers move without waiting for sync.
    public func setFullyRead(
        _ roomId: RoomId, eventId: EventId
    ) async throws(MatrixError) {
        try await accountData.setFullyRead(roomId, eventId: eventId)
        try? await writer.setFullyRead(roomId: roomId, eventId: eventId)
    }

    /// Send (or stop) a typing notification as the local user.
    public func sendTyping(_ roomId: RoomId, typing: Bool) async {
        guard let localUser else { return }
        try? await roomState.sendTyping(roomId, userId: localUser, typing: typing)
    }

    // MARK: - Private

    private func sendTextContent(
        _ roomId: RoomId, content: MessageContent,
        encrypted: Bool, transactionId: TransactionId
    ) async throws(MatrixError) {
        let transportState = messageSendSignposter.beginInterval(
            "sendTextTransport", id: messageSendSignposter.makeSignpostID(),
            "encrypted \(encrypted)")
        defer { messageSendSignposter.endInterval("sendTextTransport", transportState) }
        if encrypted {
            try await ensureShared(roomId)
            _ = try await roomCrypto.sendEncryptedContent(
                roomId, content, deviceId: ownDeviceId,
                transactionId: transactionId)
        } else {
            _ = try await messages.send(
                roomId, content: content, transactionId: transactionId)
        }
    }

    /// Encode locally-built content for a local echo (empty on
    /// internal error).
    private func echoContent<T: Encodable>(_ content: T) -> [String: AnyCodable] {
        guard
            let data = try? JSONEncoder().encode(content),
            let dict = try? JSONDecoder().decode(
                [String: AnyCodable].self, from: data)
        else { return [:] }
        return dict
    }

    /// Build a staged local-echo event for a send.
    private func stagedEcho<T: Encodable>(
        roomId: RoomId, sender: UserId, type: String, content: T,
        transactionId: TransactionId
    ) -> MessageEvent {
        MessageEvent(
            type: type,
            eventId: EventId(unchecked: "local:\(transactionId.value)"),
            sender: sender,
            roomId: roomId,
            originServerTs: Int(Date.now.timeIntervalSince1970 * 1000),
            content: echoContent(content),
            unsigned: ["transaction_id": .string(transactionId.value)])
    }
}
#endif
