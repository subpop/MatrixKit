import Foundation
import MatrixKit

/// In-memory `RoomKeySharer`: serves a fixed device list and records
/// `m.room_key` shares.
///
/// Shared fake (moved from `RoomCryptoTests`).
public actor FakeSharer: RoomKeySharer {
    public var devices: [String: [String]] = [:]
    public var shares: [(
        user: String, devices: [String],
        content: [String: AnyCodable], eventType: String
    )] = []
    public var identity = "SELFEDKEY"
    private var failedDeviceQueries = 0

    public init() {}

    /// Fix the device list served for a user.
    public func setDevices(_ devices: [String: [String]]) {
        self.devices = devices
    }

    /// Fail the next device-list lookup(s).
    public func failNextDeviceQueries(_ count: Int = 1) {
        failedDeviceQueries += count
    }

    public func deviceIds(for user: UserId) async throws(MatrixError) -> [String] {
        if failedDeviceQueries > 0 {
            failedDeviceQueries -= 1
            throw .networkError("Fake device query failure")
        }
        return devices[user.value] ?? []
    }

    public func sendEncrypted(
        eventType: String, content: [String: AnyCodable],
        to user: UserId, devices: [DeviceId]
    ) async throws(MatrixError) {
        shares.append((
            user.value, devices.map(\.value), content, eventType))
    }

    public func identityKey() async throws(MatrixError) -> String { identity }

    public func signingKey() async throws(MatrixError) -> String { "\(identity)-ed25519" }

    /// Published device keys by (user, identity key), for session
    /// attribution lookups.
    public var publishedDeviceKeys: [String: (curve25519: String, ed25519: String)] = [:]
    /// Lookups made so far, as `"user|identityKey"`.
    public var deviceKeyLookups: [String] = []
    private var failedDeviceKeyLookups = 0

    /// Publish a device for `user` reachable by either of its keys.
    public func publishDevice(user: String, curve25519: String, ed25519: String) {
        publishedDeviceKeys["\(user)|\(curve25519)"] = (curve25519, ed25519)
        publishedDeviceKeys["\(user)|\(ed25519)"] = (curve25519, ed25519)
    }

    /// Fail the next device-key lookup(s).
    public func failNextDeviceKeyLookups(_ count: Int = 1) {
        failedDeviceKeyLookups += count
    }

    public func deviceKeys(
        of user: UserId, owning identityKey: String
    ) async throws(MatrixError) -> (curve25519: String, ed25519: String)? {
        deviceKeyLookups.append("\(user.value)|\(identityKey)")
        if failedDeviceKeyLookups > 0 {
            failedDeviceKeyLookups -= 1
            throw .networkError("Fake device key lookup failure")
        }
        return publishedDeviceKeys["\(user.value)|\(identityKey)"]
    }
}

/// In-memory `RoomEventSender`: records sent room events.
///
/// Shared fake (moved from `RoomCryptoTests`).
public actor FakeRoomSender: RoomEventSender {
    public var sent: [(room: String, type: String, content: [String: AnyCodable], txn: String)] = []
    /// `stickyDurationMs` per send, parallel to `sent`.
    public var stickyDurations: [Int?] = []
    private var counter = 0

    public init() {}

    /// Clear the log between table rows sharing one sender.
    public func reset() {
        sent = []
        stickyDurations = []
    }

    public func sendEvent(
        _ roomId: RoomId,
        eventType: String,
        content: any Encodable & Sendable,
        transactionId: TransactionId,
        stickyDurationMs: Int?
    ) async throws(MatrixError) -> EventId {
        guard let dict = content as? [String: AnyCodable] else {
            throw .encodingError("FakeRoomSender only handles dict content")
        }
        counter += 1
        sent.append((roomId.value, eventType, dict, transactionId.value))
        stickyDurations.append(stickyDurationMs)
        return EventId(unchecked: "$fake\(counter)")
    }
}

/// Canned `TimelinePaging`: serves one fixed page per direction plus a
/// configurable event-context window.
///
/// Shared fake (moved from `RoomCryptoTests`).
public actor FakePager: TimelinePaging {
    public var page: PaginationChunk<MessageEvent> = PaginationChunk(start: "s")
    public var forwardPage: PaginationChunk<MessageEvent> = PaginationChunk(start: "s")
    public var calls = 0
    public var contextBefore: [MessageEvent] = []
    public var contextEvent: MessageEvent?
    public var contextAfter: [MessageEvent] = []
    public var contextStart: BatchToken?
    public var contextEnd: BatchToken?

    public init() {}

    public func paginate(
        _ roomId: RoomId,
        from: BatchToken?,
        limit: Int,
        direction: PaginationDirection
    ) async throws(MatrixError) -> PaginationChunk<MessageEvent> {
        calls += 1
        switch direction {
        case .backward: return page
        case .forward: return forwardPage
        }
    }

    public func context(
        _ roomId: RoomId,
        eventId: EventId,
        limit: Int
    ) async throws(MatrixError) -> EventContext {
        EventContext(
            roomId: roomId, focusEventId: eventId,
            eventsBefore: contextBefore, event: contextEvent,
            eventsAfter: contextAfter, start: contextStart, end: contextEnd)
    }

    public var eventsById: [EventId: MessageEvent] = [:]
    public var relationChunk: [MessageEvent] = []
    public var relationEnd: String?
    public var eventError: MatrixError?
    public var relationsError: MatrixError?

    public func event(
        _ roomId: RoomId,
        _ eventId: EventId
    ) async throws(MatrixError) -> MessageEvent {
        if let eventError { throw eventError }
        guard let event = eventsById[eventId] else { throw .notAuthenticated }
        return event
    }

    public func relations(
        _ roomId: RoomId,
        eventId: EventId,
        relType: String,
        eventType: String?,
        from: BatchToken?,
        limit: Int,
        direction: PaginationDirection
    ) async throws(MatrixError) -> RelationsResponse {
        calls += 1
        if let relationsError { throw relationsError }
        return RelationsResponse(
            chunk: relationChunk, nextBatch: relationEnd)
    }

    public func setPage(_ page: PaginationChunk<MessageEvent>) {
        self.page = page
    }

    public func setContext(
        before: [MessageEvent], focus: MessageEvent?, after: [MessageEvent],
        start: String?, end: String?
    ) {
        contextBefore = before
        contextEvent = focus
        contextAfter = after
        contextStart = start.map { BatchToken($0) }
        contextEnd = end.map { BatchToken($0) }
    }

    public func setForwardPage(_ page: PaginationChunk<MessageEvent>) {
        self.forwardPage = page
    }

    public func setEvents(_ events: [EventId: MessageEvent]) {
        self.eventsById = events
    }

    public func setRelations(chunk: [MessageEvent], nextBatch: String?) {
        self.relationChunk = chunk
        self.relationEnd = nextBatch
    }

    public func setEventError(_ error: MatrixError?) {
        self.eventError = error
    }

    public func setRelationsError(_ error: MatrixError?) {
        self.relationsError = error
    }
}
