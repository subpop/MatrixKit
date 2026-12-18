import Foundation
import MatrixKit

/// Where MatrixRTC reads and records `m.rtc.slot` state. The normalized
/// store conforms app-side (`MatrixStoreReader.rtcSlotContents` and
/// `MatrixStoreWriter.adoptRTCSlot`); MatrixRTC does not depend on it.
public protocol RTCSlotStore: Sendable {
    /// Stored slot content in `roomId`, keyed by slot ID.
    func storedSlotContents(roomId: RoomId) async throws -> [String: [String: AnyCodable]]
    /// Record a slot fetched from the server. Must not overwrite state
    /// that arrived through sync.
    func adoptSlot(roomId: RoomId, slotId: String, content: [String: AnyCodable]) async throws
}

/// Loads slot state, falling back to the server for slots the store
/// never saw.
///
/// Stores created before slots were persisted dropped `m.rtc.slot` from
/// the initial sync, so a missing slot may still exist. The first lookup
/// of such a slot fetches it directly
/// (`GET /rooms/{roomId}/state/m.rtc.slot/{slotId}`) and adopts it; a
/// confirmed absence is remembered for the loader's lifetime, and a failed
/// fetch for ``failureRetryDelay``. Slots created later arrive through sync
/// and are found in the store.
public actor RTCSlotLoader {
    /// How long a failed fetch is remembered: lookups within it rethrow
    /// the failure instead of asking the server again.
    public static let failureRetryDelay: TimeInterval = 60

    private let roomState: RoomStateClient
    private let store: any RTCSlotStore
    private let now: @Sendable () -> Date
    /// `room|slot` pairs the server confirmed have no slot.
    private var knownAbsent: Set<String> = []
    /// `room|slot` pairs whose last fetch failed, with when and why.
    private var recentFailures: [String: (at: Date, error: MatrixError)] = [:]

    public init(
        roomState: RoomStateClient, store: any RTCSlotStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.roomState = roomState
        self.store = store
        self.now = now
    }

    /// Slot contents in `roomId`, including `slotId` when it exists on
    /// the server. Throws when the store read or the fetch fails (other
    /// than not-found), so callers can tell "no slot" from "unknown".
    public func slotContents(
        roomId: RoomId, slotId: String
    ) async throws -> [String: [String: AnyCodable]] {
        var contents = try await store.storedSlotContents(roomId: roomId)
        let key = "\(roomId.value)|\(slotId)"
        guard contents[slotId] == nil, !knownAbsent.contains(key) else { return contents }
        if let failure = recentFailures[key],
           now().timeIntervalSince(failure.at) < Self.failureRetryDelay {
            throw failure.error
        }
        let fetched: [String: AnyCodable]
        do {
            fetched = try await roomState.getStateEvent(
                roomId, type: RTCIdentifier.slotEventType, stateKey: slotId)
        } catch .serverError(code: "M_NOT_FOUND", _, _) {
            knownAbsent.insert(key)
            return contents
        } catch {
            recentFailures[key] = (now(), error)
            throw error
        }
        recentFailures[key] = nil
        // Redacted or cleared slots come back empty: no slot.
        guard !fetched.isEmpty else {
            knownAbsent.insert(key)
            return contents
        }
        try await store.adoptSlot(roomId: roomId, slotId: slotId, content: fetched)
        contents[slotId] = fetched
        return contents
    }

    /// Forget confirmed absences and recent failures, e.g. after the
    /// room's state changed.
    public func reset() {
        knownAbsent.removeAll()
        recentFailures.removeAll()
    }
}
