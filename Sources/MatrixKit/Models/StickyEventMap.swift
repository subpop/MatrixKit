import Foundation

/// Key of an MSC4354 ephemeral map entry: the 4-tuple
/// `(room_id, sender, type, content.sticky_key)`, using the decrypted
/// event type.
public struct StickyMapKey: Hashable, Sendable {
    public var roomId: RoomId
    public var sender: UserId
    public var type: String
    public var stickyKey: String

    public init(roomId: RoomId, sender: UserId, type: String, stickyKey: String) {
        self.roomId = roomId
        self.sender = sender
        self.type = type
        self.stickyKey = stickyKey
    }
}

/// A decrypted sticky event that belongs to an ephemeral map, with the
/// local time its stickiness ends.
public struct StickyMapEntry: Hashable, Sendable {
    public var key: StickyMapKey
    public var event: MessageEvent
    /// Local receive time plus `unsigned.sticky_duration_remaining_ms`,
    /// the authoritative remaining duration at the time of receipt.
    public var expiresAt: Date

    public init(key: StickyMapKey, event: MessageEvent, expiresAt: Date) {
        self.key = key
        self.event = event
        self.expiresAt = expiresAt
    }

    /// An entry for `event` received at `receivedAt`, or nil when the
    /// event is not part of an ephemeral map: not currently sticky (no
    /// positive remaining duration or `sticky.duration_ms`), still
    /// encrypted, or without a string `content.sticky_key`.
    public init?(event: MessageEvent, roomId: RoomId, receivedAt: Date) {
        guard
            event.type != RoomCrypto.roomEncryptedType,
            let stickyKey = event.stickyKey,
            let duration = event.sticky?.durationMs, duration > 0,
            let remaining = event.stickyDurationRemainingMs
        else { return nil }
        self.init(
            key: StickyMapKey(
                roomId: event.roomId ?? roomId, sender: event.sender,
                type: event.type, stickyKey: stickyKey),
            event: event,
            expiresAt: receivedAt.addingTimeInterval(Double(remaining) / 1000))
    }

    /// Whether the entry is still sticky at `now`.
    public func isSticky(at now: Date) -> Bool { expiresAt > now }
}

/// The MSC4354 ephemeral map: per-key last-write-wins over sticky
/// events, resolved deterministically so every client converges.
public enum StickyEventMap {
    /// Current value per key among entries still sticky at `now`.
    ///
    /// Ties resolve as MSC4354 requires: the highest
    /// `origin_server_ts + sticky.duration_ms` (intended to expire last)
    /// wins, then the lexicographically highest event ID. Arrival order
    /// never matters.
    public static func resolve(
        _ entries: some Sequence<StickyMapEntry>, now: Date
    ) -> [StickyMapKey: StickyMapEntry] {
        var winners: [StickyMapKey: StickyMapEntry] = [:]
        for entry in entries where entry.isSticky(at: now) {
            if let current = winners[entry.key], !wins(entry, over: current) {
                continue
            }
            winners[entry.key] = entry
        }
        return winners
    }

    /// Whether `candidate` replaces `current` for the same key.
    public static func wins(_ candidate: StickyMapEntry, over current: StickyMapEntry) -> Bool {
        let lhs = intendedExpiry(candidate.event)
        let rhs = intendedExpiry(current.event)
        if lhs != rhs { return lhs > rhs }
        return current.event.eventId.value.utf8
            .lexicographicallyPrecedes(candidate.event.eventId.value.utf8)
    }

    /// `origin_server_ts + sticky.duration_ms`, the sender's intended
    /// expiry and the primary tie-break. Saturates rather than trapping:
    /// both values come off the wire.
    static func intendedExpiry(_ event: MessageEvent) -> Int {
        let (sum, overflow) = event.originServerTs
            .addingReportingOverflow(event.sticky?.durationMs ?? 0)
        return overflow ? (sum < 0 ? .max : .min) : sum
    }
}
