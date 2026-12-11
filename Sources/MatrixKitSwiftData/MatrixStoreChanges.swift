#if canImport(SwiftData)
import MatrixKit

/// Describes which room snapshots need refreshing after a persisted sync delta.
public struct MatrixStoreChangeSet: Sendable, Equatable {
    /// Rooms whose stored snapshot content changed.
    public var roomIds: Set<RoomId>
    /// Whether cross-room state changed and the complete room index must be rebuilt.
    public var requiresFullRefresh: Bool

    public init(roomIds: Set<RoomId> = [], requiresFullRefresh: Bool = false) {
        self.roomIds = roomIds
        self.requiresFullRefresh = requiresFullRefresh
    }

    public var isEmpty: Bool {
        roomIds.isEmpty && !requiresFullRefresh
    }
}
#endif
