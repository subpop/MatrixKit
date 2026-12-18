import Foundation

/// Cancellable delayed events (MSC4140): events the homeserver sends
/// after a delay unless cancelled or restarted, such as a MatrixRTC
/// leave that fires if the client disappears.
///
/// Check `ServerCapabilities.supportsDelayedEvents` and
/// `delayedEvents.maxDelayMs` before scheduling; servers reject delays
/// above the limit with `M_DELAY_TOO_LARGE`.
public actor DelayedEventsClient {
    /// Management actions on a scheduled delayed event.
    public enum Action: String, Sendable, CaseIterable {
        /// Send the event now instead of at its scheduled time.
        case send
        /// Never send the event.
        case cancel
        /// Reset the timer to now plus the original `delay_ms`.
        case restart
    }

    private let transport: MatrixTransport
    private let session: Session

    public init(transport: MatrixTransport, session: Session) {
        self.transport = transport
        self.session = session
    }

    private func token() async throws(MatrixError) -> String {
        let token = await session.accessToken
        guard !token.isEmpty else { throw .notAuthenticated }
        return token
    }

    /// Schedule `content` as an `eventType` event in `roomId`, sent after
    /// `delayMs` (`PUT /rooms/{roomId}/delayed_event/{type}/{txnId}`).
    /// Pass a `stateKey` for a state event, or a `stickyDurationMs` for
    /// a sticky event (MSC4354); the two are mutually exclusive. For
    /// encrypted rooms, schedule an envelope from
    /// `RoomCrypto.encryptContent` as `m.room.encrypted`. Returns the
    /// opaque `delay_id`.
    @discardableResult
    public func schedule(
        _ roomId: RoomId,
        eventType: String,
        content: any Encodable & Sendable,
        delayMs: Int,
        stateKey: String? = nil,
        stickyDurationMs: Int? = nil,
        transactionId: TransactionId = .random()
    ) async throws(MatrixError) -> String {
        let response: ScheduleResponse = try await transport.send(
            .put,
            path: "/_matrix/client/v3/rooms/\(roomId.pathSegmentEncoded)/delayed_event/\(eventType.pathSegmentEncoded)/\(transactionId.value.pathSegmentEncoded)",
            body: ScheduleBody(
                delayMs: delayMs, content: content, stateKey: stateKey,
                stickyDurationMs: stickyDurationMs),
            accessToken: try await token())
        return response.delayId
    }

    /// Apply `action` to a scheduled event
    /// (`POST /v1/delayed_events/{delayId}/{action}`). Retrying an
    /// action whose outcome already happened succeeds; a conflicting
    /// outcome (e.g. restarting a sent event) fails with HTTP 409.
    public func perform(_ action: Action, delayId: String) async throws(MatrixError) {
        let _: EmptyResponse = try await transport.send(
            .post,
            path: "/_matrix/client/v1/delayed_events/\(delayId.pathSegmentEncoded)/\(action.rawValue)",
            body: EmptyResponse(),
            accessToken: try await token())
    }

    /// Details of a scheduled or recently finalised delayed event
    /// (`GET /v1/delayed_events/{delayId}`).
    public func delayedEvent(_ delayId: String) async throws(MatrixError) -> DelayedEventInfo {
        try await transport.send(
            .get,
            path: "/_matrix/client/v1/delayed_events/\(delayId.pathSegmentEncoded)",
            accessToken: try await token())
    }

    private struct ScheduleBody: Encodable {
        var delayMs: Int
        var content: any Encodable & Sendable
        var stateKey: String?
        var stickyDurationMs: Int?

        private enum CodingKeys: String, CodingKey {
            case delayMs = "delay_ms"
            case content
            case stateKey = "state_key"
            case stickyDurationMs = "org.matrix.msc4354.sticky_duration_ms"  // StickyEvents.delayedEventBodyField
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(delayMs, forKey: .delayMs)
            try content.encode(to: container.superEncoder(forKey: .content))
            try container.encodeIfPresent(stateKey, forKey: .stateKey)
            try container.encodeIfPresent(stickyDurationMs, forKey: .stickyDurationMs)
        }
    }

    private struct ScheduleResponse: Decodable {
        var delayId: String

        private enum CodingKeys: String, CodingKey {
            case delayId = "delay_id"
        }
    }
}

/// A delayed event as reported by `GET /v1/delayed_events/{delayId}`.
public struct DelayedEventInfo: Hashable, Sendable, Codable {
    public var delayId: String
    public var roomId: RoomId
    public var type: String
    public var stateKey: String?
    /// Delay after scheduling (or the last restart) that the event is
    /// or was to be sent at.
    public var delayMs: Int
    /// When the event was scheduled or last restarted (ms since epoch).
    public var delayedSinceTs: Int
    /// The `content` from the scheduling request.
    public var content: [String: AnyCodable]
    /// Present once the event was sent or cancelled.
    public var finalised: Finalised?

    /// How a delayed event was finalised.
    public struct Finalised: Hashable, Sendable, Codable {
        /// The standard error that cancelled it, if one did.
        public var error: [String: AnyCodable]?
        /// The sent event's ID, if it was sent.
        public var eventId: EventId?
        /// When it was finalised (ms since epoch).
        public var finalisedTs: Int

        private enum CodingKeys: String, CodingKey {
            case error
            case eventId = "event_id"
            case finalisedTs = "finalised_ts"
        }
    }

    /// When the event is due to be sent, while still scheduled. Nil once
    /// finalised, or if the server's values overflow.
    public var scheduledSendTs: Int? {
        guard finalised == nil else { return nil }
        let (sum, overflow) = delayedSinceTs.addingReportingOverflow(delayMs)
        return overflow ? nil : sum
    }

    private enum CodingKeys: String, CodingKey {
        case delayId = "delay_id"
        case roomId = "room_id"
        case type
        case stateKey = "state_key"
        case delayMs = "delay_ms"
        case delayedSinceTs = "delayed_since_ts"
        case content
        case finalised
    }
}
