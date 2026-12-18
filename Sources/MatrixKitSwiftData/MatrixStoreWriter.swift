#if canImport(SwiftData)
import Foundation
import MatrixKit
import OSLog
import SwiftData

private nonisolated let storeWriteSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "SwiftDataWriter")
/// Incremental write path for the normalized store.
///
/// Ports the `RoomActor`/`StateStore` fold: sync deltas go in via
/// `apply(_:)` / `applySliding(_:)`, one `save()` per call. Derived state
/// (effective unread, first-unread marker, read-marker timestamps) is
/// precomputed onto `SDRoom` so `@Query` reads stay simple.
///
/// Transient send bookkeeping (transaction-ID maps, suppression set,
/// resolved-marker IDs) lives here in memory, mirroring `RoomActor`.
/// Typing notifications are intentionally dropped — ephemeral only.
@ModelActor
public actor MatrixStoreWriter {
    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private var decoder: JSONDecoder { JSONDecoder() }

    private func deduped(_ events: [MessageEvent]) -> [MessageEvent] {
        var seen = Set<EventId>()
        return events.filter { seen.insert($0.eventId).inserted }
    }

    private var localUser: String?
    private var pendingEchoes: [String: String] = [:]
    private var echoTransactions: [String: String] = [:]
    private var suppressedTransactions: Set<String> = []
    private var resolvedMarkerIds: Set<String> = []
    private var changeContinuations: [UUID: AsyncStream<MatrixStoreChangeSet>.Continuation] = [:]

    /// Subscribe to room-index changes emitted after successful relevant writes.
    public func changes() -> AsyncStream<MatrixStoreChangeSet> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<MatrixStoreChangeSet>.makeStream()
        changeContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeChangeContinuation(id) }
        }
        return stream
    }

    private func removeChangeContinuation(_ id: UUID) {
        changeContinuations[id] = nil
    }

    private func publish(_ changes: MatrixStoreChangeSet) {
        guard !changes.isEmpty else { return }
        for continuation in changeContinuations.values {
            continuation.yield(changes)
        }
    }

    // MARK: - Identity

    /// Set the local user (receipt filtering, own-message exclusion).
    /// Also persists to the meta row.
    public func setLocalUser(_ userId: UserId) throws {
        localUser = userId.value
        let meta = try fetchMeta()
        meta.localUser = userId.value
        try modelContext.save()
    }

    /// Persisted v2 cursor for the engines' `since`. See `SyncDeltaSink`.
    public var syncToken: BatchToken? {
        get throws {
            try fetchMeta().syncToken.map { BatchToken($0) }
        }
    }

    // MARK: - Delta application

    /// Apply a v2 sync delta: route per-room changes, store the cursor.
    public func apply(_ delta: SyncDelta) throws {
        let state = storeWriteSignposter.beginInterval(
            "applySyncDelta", id: storeWriteSignposter.makeSignpostID(),
            "rooms \(delta.joined.count + delta.invited.count + delta.left.count + delta.knocked.count)")
        defer { storeWriteSignposter.endInterval("applySyncDelta", state) }
        var changes = roomIndexChanges(in: delta)
        let meta = try fetchMeta()
        meta.syncToken = delta.nextBatch.value
        for (roomId, roomDelta) in delta.joined {
            if try applyJoined(roomDelta, roomId: roomId.value) {
                changes.roomIds.insert(roomId)
            }
        }
        for (roomId, roomDelta) in delta.invited {
            try applyInvite(roomDelta, roomId: roomId.value)
        }
        for (roomId, roomDelta) in delta.left {
            try applyLeft(roomDelta, roomId: roomId.value)
        }
        for (roomId, roomDelta) in delta.knocked {
            try applyKnock(roomDelta, roomId: roomId.value)
        }
        for event in delta.accountData {
            try upsertAccountData(type: event.type, content: event.content)
        }
        try pushDirectFlags()
        try deleteExpiredSticky(now: .now)
        try saveSyncDelta()
        publish(changes)
    }

    /// Apply a sliding-sync delta. Same routing as `apply(_:)` but the v2
    /// `syncToken` is untouched — the sliding `pos` cursor is
    /// connection-scoped, so the two engines never thrash one cursor.
    public func applySliding(_ delta: SyncDelta) throws {
        let state = storeWriteSignposter.beginInterval(
            "applySlidingSyncDelta", id: storeWriteSignposter.makeSignpostID(),
            "rooms \(delta.joined.count + delta.invited.count + delta.left.count + delta.knocked.count)")
        defer { storeWriteSignposter.endInterval("applySlidingSyncDelta", state) }
        var changes = roomIndexChanges(in: delta)
        let meta = try fetchMeta()
        meta.slidingPos = delta.nextBatch.value
        for (roomId, roomDelta) in delta.joined {
            if try applyJoined(roomDelta, roomId: roomId.value) {
                changes.roomIds.insert(roomId)
            }
        }
        for (roomId, roomDelta) in delta.invited {
            try applyInvite(roomDelta, roomId: roomId.value)
        }
        for (roomId, roomDelta) in delta.left {
            try applyLeft(roomDelta, roomId: roomId.value)
        }
        for (roomId, roomDelta) in delta.knocked {
            try applyKnock(roomDelta, roomId: roomId.value)
        }
        for event in delta.accountData {
            try upsertAccountData(type: event.type, content: event.content)
        }
        try pushDirectFlags()
        try deleteExpiredSticky(now: .now)
        try saveSyncDelta()
        publish(changes)
    }

    private func saveSyncDelta() throws {
        let state = storeWriteSignposter.beginInterval(
            "saveSyncDelta", id: storeWriteSignposter.makeSignpostID())
        defer { storeWriteSignposter.endInterval("saveSyncDelta", state) }
        try modelContext.save()
    }

    private func roomIndexChanges(in delta: SyncDelta) -> MatrixStoreChangeSet {
        var roomIds = Set<RoomId>()
        var requiresFullRefresh = delta.accountData.contains { $0.type == "m.direct" }

        for (roomId, joined) in delta.joined {
            let timelineState = joined.timeline.filter { $0.stateKey != nil }
            let stateEvents = joined.state + timelineState
            if stateEvents.contains(where: Self.changesSpaceGraph) {
                requiresFullRefresh = true
            }
            let hasReceipt = joined.ephemeral.contains {
                EventType(rawValue: $0.type) == .receipt
            }
            if !joined.timeline.isEmpty || !joined.state.isEmpty
                || !joined.accountData.isEmpty || !joined.heroes.isEmpty
                || joined.unreadCount != nil || joined.highlightCount != nil
                || hasReceipt
            {
                roomIds.insert(roomId)
            }
        }

        for (roomId, invited) in delta.invited {
            roomIds.insert(roomId)
            if invited.events.contains(where: { Self.changesSpaceGraph($0.type) }) {
                requiresFullRefresh = true
            }
        }
        for (roomId, left) in delta.left {
            roomIds.insert(roomId)
            if (left.state + left.timeline.filter { $0.stateKey != nil })
                .contains(where: Self.changesSpaceGraph)
            {
                requiresFullRefresh = true
            }
        }
        for roomId in delta.knocked.keys {
            roomIds.insert(roomId)
        }

        return MatrixStoreChangeSet(
            roomIds: roomIds, requiresFullRefresh: requiresFullRefresh)
    }

    private static func changesSpaceGraph(_ event: MessageEvent) -> Bool {
        changesSpaceGraph(event.type)
    }

    private static func changesSpaceGraph(_ type: String) -> Bool {
        type == "m.space.child" || type == "m.space.parent"
    }

    private static func changesSpaceGraph(_ event: StrippedStateEvent) -> Bool {
        changesSpaceGraph(event.type)
    }

    // MARK: - Joined / invite / leave / knock

    private func applyJoined(_ delta: JoinedRoomDelta, roomId: String) throws -> Bool {
        let (room, wasCreated) = try fetchRoomWithCreation(roomId)
        let previousPrevBatch = room.prevBatch
        let previousUnread = room.unread
        let previousReadMarkerTs = room.readMarkerTs
        let previousFullyRead = room.fullyRead
        var unreadEventsChanged = false
        var openedGap = false
        var cursorOverlaps = false
        if !delta.timeline.isEmpty {
            // Existing rows survive limited windows; discontinuities keep
            // their own pagination cursors instead of replacing the older one.
            var incoming = try confirmEchoes(in: delta.timeline, room: room)
            let known = Set(try eventIds(roomId: roomId))
            let id = roomId
            var oldestDescriptor = FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.roomId == id },
                sortBy: [SortDescriptor(\.ts), SortDescriptor(\.eventId)])
            oldestDescriptor.fetchLimit = 1
            let oldestKnownId = try modelContext.fetch(oldestDescriptor).first?.eventId
            cursorOverlaps = oldestKnownId == nil ||
                incoming.contains { $0.eventId.value == oldestKnownId }
            if delta.timelineLimited, let prevBatch = delta.prevBatch,
                !known.isEmpty,
                !incoming.contains(where: { known.contains($0.eventId.value) }),
                let oldest = incoming.min(by: { $0.originServerTs < $1.originServerTs })
            {
                var newestDescriptor = FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate { $0.roomId == id && $0.sendState == nil },
                    sortBy: [SortDescriptor(\.ts, order: .reverse),
                             SortDescriptor(\.eventId, order: .reverse)])
                newestDescriptor.fetchLimit = 1
                let olderEventId = try modelContext.fetch(newestDescriptor).first?.eventId
                var gaps = try room.timelineGaps.map {
                    try decoder.decode([StoredTimelineGap].self, from: $0)
                } ?? []
                if let olderEventId {
                    gaps.append(StoredTimelineGap(
                        newerEventId: oldest.eventId.value,
                        olderEventId: olderEventId, prevBatch: prevBatch.value))
                    room.timelineGaps = try encoder.encode(gaps)
                    openedGap = true
                }
            }
            incoming.removeAll { known.contains($0.eventId.value) }
            incoming = deduped(incoming)
            unreadEventsChanged = incoming.contains {
                Self.promotedFlags(for: $0).isMessageLike
            }
            for event in incoming {
                try insertEvent(event, roomId: roomId, room: room)
            }
            if let maxTs = incoming.map(\.originServerTs).max() {
                room.latestMessageTs = max(room.latestMessageTs, maxTs)
            }
            try foldRedactions(incoming: incoming, roomId: roomId)
        }
        if let prevBatch = delta.prevBatch {
            if !openedGap && cursorOverlaps && room.timelineGaps == nil
                && (delta.timelineLimited || room.prevBatch == nil)
            {
                room.prevBatch = prevBatch.value
                room.prevBatchTs = delta.timeline.map(\.originServerTs).min()
            }
        }
        if !delta.state.isEmpty {
            try applyStateEvents(delta.state, room: room)
        }
        // Timeline-embedded state is not repeated in `state` by the
        // server, so fold it too (newest-last wins).
        let timelineState = delta.timeline.filter { $0.stateKey != nil }
        if !timelineState.isEmpty {
            try applyStateEvents(timelineState, room: room)
        }
        if !delta.heroes.isEmpty {
            room.heroes = try encoder.encode(delta.heroes.map(\.value))
        }
        if !delta.ephemeral.isEmpty {
            try applyEphemeral(delta.ephemeral, room: room)
        }
        try applyRoomAccountData(delta.accountData, room: room)
        try ingestSticky(delta, roomId: roomId, receivedAt: .now)
        // A nil count means the server omitted it (e.g. a receipt-only
        // update), not that it dropped to zero.
        if let unread = delta.unreadCount, room.unread != unread {
            room.unread = unread
        }
        if let highlight = delta.highlightCount, room.highlight != highlight {
            room.highlight = highlight
        }
        let unreadStateChanged = room.unread != previousUnread
            || room.readMarkerTs != previousReadMarkerTs
            || room.fullyRead != previousFullyRead
        if unreadEventsChanged || unreadStateChanged {
            try recomputeUnread(room: room)
        }
        let changedMembership = room.membership != Membership.join.rawValue
        if changedMembership {
            room.membership = Membership.join.rawValue
            room.inviterId = nil
        }
        return wasCreated || changedMembership || room.prevBatch != previousPrevBatch
    }

    private func applyInvite(_ delta: InvitedRoomDelta, roomId: String) throws {
        let room = try fetchRoom(roomId, membership: Membership.invite.rawValue)
        room.membership = Membership.invite.rawValue
        room.inviterId = delta.inviter?.value
        try applyStrippedState(delta.events, room: room)
    }

    private func applyLeft(_ delta: LeftRoomDelta, roomId: String) throws {
        let room = try fetchRoom(roomId, membership: Membership.leave.rawValue)
        if !delta.timeline.isEmpty {
            let known = Set(try eventIds(roomId: roomId))
            let incoming = deduped(
                delta.timeline.filter { !known.contains($0.eventId.value) })
            for event in incoming {
                try insertEvent(event, roomId: roomId, room: room)
            }
            if let maxTs = incoming.map(\.originServerTs).max() {
                room.latestMessageTs = max(room.latestMessageTs, maxTs)
            }
            try foldRedactions(incoming: incoming, roomId: roomId)
        }
        if !delta.state.isEmpty {
            try applyStateEvents(delta.state, room: room)
        }
        let timelineState = delta.timeline.filter { $0.stateKey != nil }
        if !timelineState.isEmpty {
            try applyStateEvents(timelineState, room: room)
        }
        try applyRoomAccountData(delta.accountData, room: room)
        room.membership = Membership.leave.rawValue
        room.inviterId = nil
        // Sticky events are only delivered to joined users; a left room's
        // ephemeral maps would only go stale.
        try removeStickyEvents(roomId: roomId)
    }

    private func applyKnock(_ delta: KnockedRoomDelta, roomId: String) throws {
        let room = try fetchRoom(roomId, membership: Membership.knock.rawValue)
        room.membership = Membership.knock.rawValue
        room.inviterId = nil
        try applyStrippedState(delta.events, room: room)
    }

    // MARK: - Local mutations (echoes, history, healing)

    /// Stage a locally-echoed send, tracked by transaction ID until sync
    /// confirms it or it is failed/cancelled.
    public func stageEcho(
        _ event: MessageEvent, roomId: RoomId, transactionId: TransactionId
    ) throws {
        let state = storeWriteSignposter.beginInterval(
            "stageEcho", id: storeWriteSignposter.makeSignpostID())
        defer { storeWriteSignposter.endInterval("stageEcho", state) }
        let room = try fetchRoom(roomId.value)
        pendingEchoes[transactionId.value] = event.eventId.value
        echoTransactions[event.eventId.value] = transactionId.value
        try insertEvent(
            event, roomId: roomId.value, room: room,
            sendState: "pending")
        try modelContext.save()
    }

    /// Replace a failed local echo with a fresh pending echo. Active or
    /// unconfirmed sends cannot be replaced.
    @discardableResult
    public func replaceFailedEcho(
        eventId: EventId, with event: MessageEvent,
        roomId: RoomId, transactionId: TransactionId
    ) throws -> Bool {
        let oldId = eventId.value
        let newId = event.eventId.value
        guard oldId.hasPrefix("local:"),
              newId == "local:\(transactionId.value)",
              event.roomId == roomId,
              echoTransactions[oldId] == nil
        else { return false }

        let descriptor = FetchDescriptor<SDRoomEvent>(
            predicate: #Predicate {
                $0.eventId == oldId && $0.roomId == roomId.value
            })
        guard let oldRow = try modelContext.fetch(descriptor).first,
              oldRow.sendState == "failed"
        else { return false }

        let room = try fetchRoom(roomId.value)
        modelContext.delete(oldRow)
        do {
            try insertEvent(event, roomId: roomId.value, room: room, sendState: "pending")
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
        pendingEchoes[transactionId.value] = newId
        echoTransactions[newId] = transactionId.value
        return true
    }

    /// Mark a staged send failed, keeping its echo visible with the reason.
    public func failEcho(transactionId: TransactionId, reason: String) throws {
        guard let echoId = pendingEchoes.removeValue(forKey: transactionId.value) else { return }
        echoTransactions.removeValue(forKey: echoId)
        let id = echoId
        let row = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.eventId == id })).first
        row?.sendState = "failed"
        row?.sendFailureReason = reason
        try modelContext.save()
    }

    /// Drop a staged send. Returns false when no echo holds the transaction.
    @discardableResult
    public func cancelEcho(transactionId: TransactionId) throws -> Bool {
        guard let echoId = pendingEchoes.removeValue(forKey: transactionId.value) else {
            return false
        }
        echoTransactions.removeValue(forKey: echoId)
        let id = echoId
        if let row = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.eventId == id })).first
        {
            modelContext.delete(row)
        }
        try modelContext.save()
        return true
    }

    /// Delete a local echo row by event ID, including echoes that already
    /// failed (or survived a relaunch) and no longer have a staged
    /// transaction. Returns false when no such row exists.
    @discardableResult
    public func discardLocalEcho(eventId: EventId) throws -> Bool {
        let id = eventId.value
        guard let row = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.eventId == id })).first
        else { return false }
        if let txn = echoTransactions.removeValue(forKey: id) {
            pendingEchoes.removeValue(forKey: txn)
        }
        modelContext.delete(row)
        try modelContext.save()
        return true
    }

    /// The staged transaction behind an echo event ID, if any.
    public func echoTransactionId(for eventId: EventId) -> TransactionId? {
        echoTransactions[eventId.value].map { TransactionId($0) }
    }

    /// Drop future server confirmations for a transaction (after
    /// `cancelEcho`).
    public func suppressTransaction(_ transactionId: TransactionId) {
        suppressedTransactions.insert(transactionId.value)
    }

    /// Insert older events from `/messages` pagination. Existing rows win
    /// on overlap; the cursor always advances.
    public func prependHistory(
        _ events: [MessageEvent], roomId: RoomId, prevBatch: BatchToken?
    ) throws {
        let room = try fetchRoom(roomId.value)
        let known = Set(try eventIds(roomId: roomId.value))
        for event in deduped(events)
        where !known.contains(event.eventId.value) {
            try insertEvent(event, roomId: roomId.value, room: room)
        }
        room.prevBatch = prevBatch?.value
        if let minTs = events.map(\.originServerTs).min() {
            room.prevBatchTs = minTs
        }
        room.historyGapEventId = nil
        try recomputeUnread(room: room)
        try modelContext.save()
    }

    /// Backfill one interior gap from its own cursor. Only an event-ID
    /// overlap proves that the two retained windows have joined.
    public func fillTimelineGap(
        _ events: [MessageEvent], roomId: RoomId,
        newerEventId: String, end: BatchToken?
    ) throws {
        let room = try fetchRoom(roomId.value)
        var gaps = try room.timelineGaps.map {
            try decoder.decode([StoredTimelineGap].self, from: $0)
        } ?? []
        guard let index = gaps.firstIndex(where: { $0.newerEventId == newerEventId }) else { return }
        let known = Set(try eventIds(roomId: roomId.value))
        let bridged = events.contains { $0.eventId.value == gaps[index].olderEventId }
        for event in deduped(events) where !known.contains(event.eventId.value) {
            try insertEvent(event, roomId: roomId.value, room: room)
        }
        if bridged {
            gaps.remove(at: index)
        } else if let end {
            gaps[index].prevBatch = end.value
        }
        room.timelineGaps = gaps.isEmpty ? nil : try encoder.encode(gaps)
        try recomputeUnread(room: room)
        try modelContext.save()
    }

    /// Insert events fetched for a timeline context or forward page without
    /// changing the room's backward-history cursor.
    public func insertHistory(_ events: [MessageEvent], roomId: RoomId) throws {
        let room = try fetchRoom(roomId.value)
        let known = Set(try eventIds(roomId: roomId.value))
        for event in deduped(events)
        where !known.contains(event.eventId.value) {
            try insertEvent(event, roomId: roomId.value, room: room)
        }
        if let latestTs = events.map(\.originServerTs).max() {
            room.latestMessageTs = max(room.latestMessageTs, latestTs)
        }
        try recomputeUnread(room: room)
        try modelContext.save()
    }

    /// Resolve a history gap using events recovered from `/context`
    /// around `historyGapEventId`. Identical to `prependHistory` —
    /// insertion, cursor adoption, and anchor clearing are the same —
    /// under a name that matches the `/context` recovery flow rather
    /// than `/messages` pagination.
    public func resolveHistoryGap(
        _ events: [MessageEvent], roomId: RoomId, prevBatch: BatchToken?
    ) throws {
        try prependHistory(events, roomId: roomId, prevBatch: prevBatch)
    }

    /// Delete locally cached timeline rows older than `cutoff`. Local only.
    /// Each room always keeps its newest `minimum` message-like events
    /// (and everything interleaved with them), so no room looks empty.
    /// Returns the IDs of rooms that lost rows.
    @discardableResult
    public func trimEvents(
        olderThan cutoff: Date, keepingLatestMessages minimum: Int = 50
    ) throws -> [RoomId] {
        let cutoffTs = Int(cutoff.timeIntervalSince1970 * 1000)
        var changed: [RoomId] = []
        for room in try modelContext.fetch(FetchDescriptor<SDRoom>())
        where try trimRoom(room, cutoffTs: cutoffTs, minimum: minimum) {
            changed.append(RoomId(unchecked: room.roomId))
        }
        if !changed.isEmpty {
            try modelContext.save()
        }
        return changed
    }

    /// One room's trim pass, factored out of `trimEvents` so the
    /// per-room fetch/delete/anchor steps aren't duplicated across the
    /// room loop. Deletes rows below the effective threshold (`cutoff`,
    /// floored by the newest `minimum` message-like events), never
    /// touching pending/failed echoes. Sets `historyGapEventId` when the
    /// deletion opens a hole `prevBatch` can no longer reach. Returns
    /// whether any row was deleted.
    private func trimRoom(
        _ room: SDRoom, cutoffTs: Int, minimum: Int
    ) throws -> Bool {
        let id = room.roomId
        var newest = FetchDescriptor<SDRoomEvent>(
            predicate: #Predicate { $0.roomId == id && $0.isMessageLike },
            sortBy: [SortDescriptor(\.ts, order: .reverse)])
        newest.fetchLimit = minimum
        let floor = try modelContext.fetch(newest)
        guard floor.count >= minimum, let floorTs = floor.last?.ts else {
            return false
        }
        let threshold = min(cutoffTs, floorTs)
        let toDelete = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(predicate: #Predicate {
                $0.roomId == id && $0.ts < threshold && $0.sendState == nil
            }))
        guard !toDelete.isEmpty else { return false }
        if let data = room.timelineGaps {
            let deleted = Set(toDelete.map(\.eventId))
            var gaps = try decoder.decode([StoredTimelineGap].self, from: data)
            if let frontier = gaps.last(where: {
                deleted.contains($0.olderEventId) && !deleted.contains($0.newerEventId)
            }) {
                let anchor = frontier.newerEventId
                room.prevBatch = frontier.prevBatch
                room.prevBatchTs = try modelContext.fetch(FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate { $0.roomId == id && $0.eventId == anchor }
                )).first?.ts
            }
            gaps.removeAll {
                deleted.contains($0.olderEventId) || deleted.contains($0.newerEventId)
            }
            room.timelineGaps = gaps.isEmpty ? nil : try encoder.encode(gaps)
        }
        for row in toDelete {
            modelContext.delete(row)
        }
        var oldest = FetchDescriptor<SDRoomEvent>(
            predicate: #Predicate {
                $0.roomId == id && ($0.ts >= threshold || $0.sendState != nil)
            },
            sortBy: [SortDescriptor(\.ts)])
        oldest.fetchLimit = 1
        if let first = try modelContext.fetch(oldest).first,
            room.prevBatchTs == nil || room.prevBatchTs! < threshold
        {
            room.historyGapEventId = first.eventId
        }
        try recomputeUnread(room: room)
        return true
    }

    /// Record the latest fully-read event (drives unread badges).
    public func setFullyRead(roomId: RoomId, eventId: EventId) throws {
        let room = try fetchRoom(roomId.value)
        try adoptFullyRead(eventId.value, room: room)
        try recomputeUnread(room: room)
        try modelContext.save()
    }

    /// Every room whose fully-read marker needs a single-event fetch: an
    /// ID is known but its event is absent from the store. See
    /// `MarkerHealingStore`.
    public func markersNeedingResolution() throws
        -> [(roomId: RoomId, marker: EventId)]
    {
        var out: [(roomId: RoomId, marker: EventId)] = []
        for room in try modelContext.fetch(FetchDescriptor<SDRoom>()) {
            guard let marker = room.fullyRead,
                  !resolvedMarkerIds.contains(marker)
            else { continue }
            let id = marker
            let found = try modelContext.fetch(
                FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate { $0.eventId == id })).first
            if found == nil {
                out.append((
                    roomId: RoomId(unchecked: room.roomId),
                    marker: EventId(unchecked: marker)))
            }
        }
        return out
    }

    /// Adopt a fetched fully-read timestamp. Max-only, like receipts;
    /// stale fetches (marker moved on) are ignored.
    public func adoptResolvedMarkerTs(
        _ eventId: EventId, roomId: RoomId, ts: Int
    ) throws {
        let room = try fetchRoom(roomId.value)
        guard eventId.value == room.fullyRead else { return }
        resolvedMarkerIds.insert(eventId.value)
        room.readMarkerTs = max(room.readMarkerTs ?? Int.min, ts)
        try recomputeUnread(room: room)
        try modelContext.save()
        publish(MatrixStoreChangeSet(roomIds: [roomId]))
    }

    /// Adopt an out-of-band avatar URL (healed via a direct state fetch).
    public func adoptAvatarURL(_ url: MXCURI?, roomId: RoomId) throws {
        let room = try fetchRoom(roomId.value)
        room.avatarURL = url?.value
        try modelContext.save()
    }

    /// Adopt an out-of-band member entry. Never overwrites sync state.
    public func adoptMember(
        _ userId: UserId, content: MemberContent, roomId: RoomId
    ) throws {
        let key = "\(roomId.value)|\(userId.value)"
        let existing = try modelContext.fetch(
            FetchDescriptor<SDRoomMember>(
                predicate: #Predicate { $0.key == key })).first
        guard existing == nil else { return }
        let room = try fetchRoom(roomId.value)
        let row = SDRoomMember(
            roomId: roomId.value, userId: userId.value,
            membership: content.membership.rawValue,
            displayname: content.displayname,
            avatarUrl: content.avatarUrl,
            reason: content.reason,
            isDirect: content.isDirect)
        row.room = room
        modelContext.insert(row)
        try modelContext.save()
    }

    /// Merge member profiles fetched out of band (e.g. the `/members`
    /// response backing a room-details view). Unknown users are adopted
    /// outright; for known users only previously-missing profile fields
    /// are filled in — sync state stays authoritative for membership.
    public func mergeMemberProfiles(
        _ profiles: [UserId: MemberContent], roomId: RoomId
    ) throws {
        let room = try fetchRoom(roomId.value)
        // One fetch, not one per member: per-key fetches evaluate the
        // predicate against every stored member row in-process, stalling
        // (O(members × table)) on rooms with large memberships — observed
        // pinning the main thread for 10s+ on a ~1k-member space detail.
        let id = roomId.value
        let existing = Dictionary(
            uniqueKeysWithValues: try modelContext.fetch(
                FetchDescriptor<SDRoomMember>(
                    predicate: #Predicate { $0.roomId == id }))
                .map { ($0.key, $0) })
        for (userId, fetched) in profiles {
            let key = "\(roomId.value)|\(userId.value)"
            if let row = existing[key] {
                if row.displayname == nil {
                    row.displayname = fetched.displayname
                }
                if row.avatarUrl == nil {
                    row.avatarUrl = fetched.avatarUrl
                }
            } else {
                let row = SDRoomMember(
                    roomId: roomId.value, userId: userId.value,
                    membership: fetched.membership.rawValue,
                    displayname: fetched.displayname,
                    avatarUrl: fetched.avatarUrl,
                    reason: fetched.reason,
                    isDirect: fetched.isDirect)
                row.room = room
                modelContext.insert(row)
            }
        }
        try modelContext.save()
    }

    /// Merge a homeserver member response without constructing an
    /// intermediate profile map on the caller's actor.
    public func mergeMemberProfiles(
        _ profiles: [MemberInfo], roomId: RoomId
    ) throws {
        var profilesByUser: [UserId: MemberContent] = [:]
        profilesByUser.reserveCapacity(profiles.count)
        for profile in profiles {
            profilesByUser[UserId(unchecked: profile.stateKey)] = profile.content
        }
        try mergeMemberProfiles(profilesByUser, roomId: roomId)
    }

    /// Adopt fetched hierarchy rows for a space (overwrites), so the
    /// detail view's next open renders from the store without a network
    /// round trip. Unknown spaces are created with `.leave` membership
    /// so browsing stays out of joined lists (sync corrects membership
    /// afterwards); existing rooms keep theirs.
    public func setHierarchy(
        _ children: [SpaceChild], directChildren: [SpaceChildEdge] = [],
        nextBatch: BatchToken?, for spaceId: RoomId
    ) throws {
        let room = try fetchRoom(
            spaceId.value, membership: Membership.leave.rawValue)
        room.hierarchyChildren = try encoder.encode(children)
        room.hierarchyDirectChildren = try encoder.encode(directChildren)
        room.hierarchyNextBatch = nextBatch?.value
        try modelContext.save()
        publish(MatrixStoreChangeSet(requiresFullRefresh: true))
    }

    /// Adopt permission-relevant state fetched after a room-state cache miss.
    public func setRoomPermissionState(
        _ roomId: RoomId,
        createEventSender: UserId,
        createEventContent: [String: AnyCodable],
        powerLevels: [String: AnyCodable]?
    ) throws {
        let id = roomId.value
        guard let room = try modelContext.fetch(
            FetchDescriptor<SDRoom>(predicate: #Predicate { $0.roomId == id })
        ).first else { return }
        room.createEventSender = createEventSender.value
        room.createEventContent = try encoder.encode(createEventContent)
        room.roomVersion = createEventContent["room_version"]?.stringValue ?? "1"
        room.powerLevelsContent = try powerLevels.map { try encoder.encode($0) }
        room.isSpace = createEventContent["type"]?.stringValue == "m.space"
        try modelContext.save()
    }

    // MARK: - Decryption support

    /// Stored events still ciphertext, as value types for a decryptor
    /// running outside the writer. Includes sticky events awaiting a
    /// room key that are not also timeline rows.
    public func encryptedEvents(roomId: RoomId) throws -> [MessageEvent] {
        let id = roomId.value
        let type = RoomCrypto.roomEncryptedType
        let rows = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.roomId == id && $0.type == type }))
        var events = rows.compactMap { try? decodeEvent($0) }
        let timelineIds = Set(events.map(\.eventId))
        let sticky = try modelContext.fetch(
            FetchDescriptor<SDStickyEvent>(
                predicate: #Predicate { $0.roomId == id && $0.type == type }))
        events += sticky.compactMap { row in
            guard let event = try? decoder.decode(MessageEvent.self, from: row.event),
                !timelineIds.contains(event.eventId)
            else { return nil }
            return event
        }
        return events
    }

    /// Write back a decrypted event, matching the ciphertext row by ID.
    /// A pending sticky row with the same ID is promoted into its
    /// ephemeral map (or dropped when the plaintext has no `sticky_key`).
    public func replaceEvent(_ event: MessageEvent, roomId: RoomId) throws {
        let id = event.eventId.value
        try promoteStickyEvent(event)
        guard let row = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.eventId == id })).first
        else {
            // Sticky-only events have no timeline row to rewrite.
            if modelContext.hasChanges { try modelContext.save() }
            return
        }
        row.type = event.type
        row.sender = event.sender.value
        row.stateKey = event.stateKey
        row.redacts = event.redacts?.value
        row.ts = event.originServerTs
        row.content = try encoder.encode(event.content)
        row.unsigned = try event.unsigned.map { try encoder.encode($0) }
        row.searchableText = Self.searchableText(type: event.type, content: event.content)
        let flags = Self.promotedFlags(for: event)
        row.isState = flags.isState
        row.isMessageLike = flags.isMessageLike
        row.relType = flags.relType
        row.threadRootId = flags.threadRootId
        try modelContext.save()
    }

    // MARK: - Sticky events (MSC4354)

    /// Record a joined room's sticky events: the `sticky` section plus
    /// sticky events inside the timeline (the server sends each in only
    /// one of the two). Events arrive decrypted when keys were known;
    /// ciphertext is kept so a late room key can promote it. Incoming
    /// redactions end the stickiness of their targets.
    private func ingestSticky(
        _ delta: JoinedRoomDelta, roomId: String, receivedAt: Date
    ) throws {
        let candidates = delta.sticky + delta.timeline.filter { $0.sticky != nil }
        for event in candidates {
            try upsertSticky(event, roomId: roomId, receivedAt: receivedAt)
        }
        let redacted = (delta.timeline + delta.sticky)
            .filter { EventType(rawValue: $0.type) == .redaction }
            .compactMap { $0.redacts?.value }
        for target in redacted {
            try deleteSticky(#Predicate { $0.eventId == target })
        }
    }

    private func upsertSticky(
        _ event: MessageEvent, roomId: String, receivedAt: Date
    ) throws {
        let room = RoomId(unchecked: roomId)
        let isCiphertext = event.type == RoomCrypto.roomEncryptedType
        let expiresAt: Date
        let stickyKey: String?
        if let entry = StickyMapEntry(event: event, roomId: room, receivedAt: receivedAt) {
            expiresAt = entry.expiresAt
            stickyKey = entry.key.stickyKey
        } else if isCiphertext,
            let duration = event.sticky?.durationMs, duration > 0,
            let remaining = event.stickyDurationRemainingMs
        {
            expiresAt = receivedAt.addingTimeInterval(Double(remaining) / 1000)
            stickyKey = nil
        } else {
            // Not sticky now, or plaintext outside any ephemeral map.
            return
        }
        let id = event.eventId.value
        let data = try encoder.encode(event)
        let info = try event.encryptionInfo.map { try encoder.encode($0) }
        if let row = try modelContext.fetch(
            FetchDescriptor<SDStickyEvent>(predicate: #Predicate { $0.eventId == id })
        ).first {
            // A repeat delivery: never regress a decrypted row to
            // ciphertext, otherwise take the fresher remaining duration.
            guard !(isCiphertext && row.stickyKey != nil) else { return }
            row.type = event.type
            row.stickyKey = stickyKey
            row.expiresAt = expiresAt
            row.event = data
            row.encryptionInfo = info
            return
        }
        modelContext.insert(SDStickyEvent(
            eventId: id, roomId: roomId, sender: event.sender.value,
            type: event.type, stickyKey: stickyKey, expiresAt: expiresAt, event: data,
            encryptionInfo: info))
    }

    /// Fold a late decryption into a pending sticky row, keeping the
    /// row's own `sticky`, `unsigned`, and expiry: timeline rows do not
    /// persist `sticky`, so the decrypted copy may lack it.
    private func promoteStickyEvent(_ decrypted: MessageEvent) throws {
        let id = decrypted.eventId.value
        guard
            decrypted.type != RoomCrypto.roomEncryptedType,
            let row = try modelContext.fetch(
                FetchDescriptor<SDStickyEvent>(predicate: #Predicate { $0.eventId == id })
            ).first,
            row.stickyKey == nil,
            var stored = try? decoder.decode(MessageEvent.self, from: row.event)
        else { return }
        guard let stickyKey = decrypted.stickyKey else {
            modelContext.delete(row)
            return
        }
        stored.type = decrypted.type
        stored.content = decrypted.content
        row.type = decrypted.type
        row.stickyKey = stickyKey
        row.event = try encoder.encode(stored)
        row.encryptionInfo = try decrypted.encryptionInfo.map { try encoder.encode($0) }
    }

    /// Drop sticky events whose stickiness ended by `now` and save.
    /// Delta application prunes on its own; call this to reclaim rows
    /// between syncs.
    public func pruneExpiredStickyEvents(now: Date) throws {
        try deleteExpiredSticky(now: now)
        if modelContext.hasChanges { try modelContext.save() }
    }

    private func deleteExpiredSticky(now: Date) throws {
        try deleteSticky(#Predicate { $0.expiresAt <= now })
    }

    private func removeStickyEvents(roomId: String) throws {
        try deleteSticky(#Predicate { $0.roomId == roomId })
    }

    /// Fetch-then-delete rather than a batch delete, so rows inserted
    /// earlier in the same unsaved delta are matched too.
    private func deleteSticky(_ predicate: Predicate<SDStickyEvent>) throws {
        for row in try modelContext.fetch(FetchDescriptor(predicate: predicate)) {
            modelContext.delete(row)
        }
    }

    /// All stored events for a room, oldest first, as value types.
    public func storedEvents(roomId: RoomId) throws -> [MessageEvent] {
        let rows = try modelContext.fetch(
            SDRoomEvent.timelineDescriptor(roomId: roomId.value))
        return rows.compactMap { try? decodeEvent($0) }
    }

    /// The sender's stored reaction events in a room, including staged
    /// echoes. Decodes only reactions, so the cost doesn't grow with the
    /// room's history.
    public func storedReactions(roomId: RoomId, sender: UserId) throws -> [MessageEvent] {
        let room = roomId.value
        let from = sender.value
        let reactionType = EventType.reaction.rawValue
        let rows = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate {
                    $0.roomId == room && $0.sender == from && $0.type == reactionType
                }))
        return rows.compactMap { try? decodeEvent($0) }
    }

    /// IDs of all known rooms, regardless of membership. See
    /// `CiphertextStore`.
    public func roomIds() throws -> [RoomId] {
        try modelContext.fetch(FetchDescriptor<SDRoom>())
            .map { RoomId(unchecked: $0.roomId) }
    }

    // MARK: - Private fetch helpers

    private func fetchMeta() throws -> SDStoreMeta {
        if let meta = try modelContext.fetch(
            FetchDescriptor<SDStoreMeta>(
                predicate: #Predicate { $0.id == "meta" })).first
        {
            return meta
        }
        let meta = SDStoreMeta()
        modelContext.insert(meta)
        return meta
    }

    private func fetchRoom(
        _ roomId: String, membership: String = Membership.join.rawValue
    ) throws -> SDRoom {
        try fetchRoomWithCreation(roomId, membership: membership).room
    }

    private func fetchRoomWithCreation(
        _ roomId: String, membership: String = Membership.join.rawValue
    ) throws -> (room: SDRoom, wasCreated: Bool) {
        let id = roomId
        if let room = try modelContext.fetch(
            FetchDescriptor<SDRoom>(
                predicate: #Predicate { $0.roomId == id })).first
        {
            return (room, false)
        }
        let room = SDRoom(roomId: roomId, membership: membership)
        modelContext.insert(room)
        return (room, true)
    }

    private func eventIds(roomId: String) throws -> [String] {
        let id = roomId
        let state = storeWriteSignposter.beginInterval(
            "fetchExistingEventIDs", id: storeWriteSignposter.makeSignpostID())
        do {
            let ids = try modelContext.fetch(
                FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate { $0.roomId == id })).map(\.eventId)
            storeWriteSignposter.endInterval(
                "fetchExistingEventIDs", state, "rows \(ids.count)")
            return ids
        } catch {
            storeWriteSignposter.endInterval("fetchExistingEventIDs", state, "failed")
            throw error
        }
    }

    private func upsertAccountData(
        type: String, content: [String: AnyCodable]
    ) throws {
        let key = type
        let data = try encoder.encode(content)
        if let row = try modelContext.fetch(
            FetchDescriptor<SDAccountData>(
                predicate: #Predicate { $0.type == key })).first
        {
            row.content = data
        } else {
            modelContext.insert(SDAccountData(type: type, content: data))
        }
    }

    /// Push `m.direct` membership into each room's direct flag.
    private func pushDirectFlags() throws {
        let key = "m.direct"
        guard let direct = try modelContext.fetch(
            FetchDescriptor<SDAccountData>(
                predicate: #Predicate { $0.type == key })).first,
            let userId = localUser,
            let content = try? decoder.decode(
                [String: AnyCodable].self, from: direct.content),
            let rooms = content[userId]?.arrayValue
        else { return }
        let ids = Set(rooms.compactMap { $0.stringValue })
        for room in try modelContext.fetch(FetchDescriptor<SDRoom>()) {
            room.isDirect = ids.contains(room.roomId)
        }
    }

    // MARK: - Event rows

    private func insertEvent(
        _ event: MessageEvent, roomId: String, room: SDRoom,
        sendState: String? = nil, sendFailureReason: String? = nil
    ) throws {
        let flags = Self.promotedFlags(for: event)
        let row = SDRoomEvent(
            roomId: roomId,
            eventId: event.eventId.value,
            ts: event.originServerTs,
            type: event.type,
            sender: event.sender.value,
            stateKey: event.stateKey,
            redacts: event.redacts?.value,
            content: try encoder.encode(event.content),
            unsigned: try event.unsigned.map { try encoder.encode($0) },
            searchableText: Self.searchableText(type: event.type, content: event.content),
            isState: flags.isState,
            isMessageLike: flags.isMessageLike,
            relType: flags.relType,
            threadRootId: flags.threadRootId,
            sendState: sendState,
            sendFailureReason: sendFailureReason)
        row.room = room
        modelContext.insert(row)
    }

    private func decodeEvent(_ row: SDRoomEvent) throws -> MessageEvent {
        let content = try decoder.decode(
            [String: AnyCodable].self, from: row.content)
        let unsigned = try row.unsigned.map {
            try decoder.decode([String: AnyCodable].self, from: $0)
        }
        return MessageEvent(
            type: row.type,
            eventId: EventId(unchecked: row.eventId),
            sender: UserId(unchecked: row.sender),
            roomId: RoomId(unchecked: row.roomId),
            stateKey: row.stateKey,
            redacts: row.redacts.map(EventId.init(unchecked:)),
            originServerTs: row.ts,
            content: content,
            unsigned: unsigned)
    }

    private nonisolated static func searchableText(
        type: String, content: [String: AnyCodable]
    ) -> String {
        guard type == EventType.roomMessage.rawValue || type == "m.sticker" else {
            return ""
        }
        return content["m.new_content"]?.objectValue?["body"]?.stringValue
            ?? content["body"]?.stringValue
            ?? ""
    }

    private nonisolated static func promotedFlags(
        for event: MessageEvent
    ) -> (isState: Bool, isMessageLike: Bool, relType: String?, threadRootId: String?) {
        let isState = event.stateKey != nil
        let isMessageLike =
            event.type == EventType.roomMessage.rawValue
                || event.type == EventType.sticker.rawValue
                || EventType(rawValue: event.type) == .pollStart
        let relation = event.wireRelation
        return (
            isState, isMessageLike,
            relation?.relType?.rawValue,
            relation?.eventId?.value
        )
    }

    // MARK: - Echo confirmation & redactions

    /// Resolve staged echoes against server confirmations. Returns the
    /// events to insert (suppressed zombies dropped, echoes replaced).
    private func confirmEchoes(
        in events: [MessageEvent], room: SDRoom
    ) throws -> [MessageEvent] {
        var events = events
        if !suppressedTransactions.isEmpty {
            let suppressed = suppressedTransactions
            events.removeAll {
                guard let txn = $0.unsigned?["transaction_id"]?.stringValue
                else { return false }
                return suppressed.contains(txn)
            }
        }
        guard !pendingEchoes.isEmpty else { return events }
        return try events.map { event in
            guard
                let txn = event.unsigned?["transaction_id"]?.stringValue,
                let echoId = pendingEchoes[txn]
            else { return event }
            pendingEchoes.removeValue(forKey: txn)
            echoTransactions.removeValue(forKey: echoId)
            let id = echoId
            if let row = try modelContext.fetch(
                FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate { $0.eventId == id })).first
            {
                modelContext.delete(row)
            }
            return event
        }
    }

    /// Stamp `redacted_because` onto stored targets of incoming
    /// redactions and prune their content. Never overwrites a
    /// server-supplied stamp.
    private func foldRedactions(
        incoming: [MessageEvent], roomId: String
    ) throws {
        for redaction in incoming
        where EventType(rawValue: redaction.type) == .redaction {
            guard let target = redaction.redacts else { continue }
            let id = target.value
            guard let row = try modelContext.fetch(
                FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate { $0.eventId == id })).first
            else { continue }
            var unsigned: [String: AnyCodable]
            if let data = row.unsigned {
                unsigned = (try? decoder.decode(
                    [String: AnyCodable].self, from: data)) ?? [:]
            } else {
                unsigned = [:]
            }
            guard unsigned["redacted_because"] == nil else { continue }
            unsigned["redacted_because"] = .object([
                "type": .string(redaction.type),
                "event_id": .string(redaction.eventId.value),
                "sender": .string(redaction.sender.value),
                "redacts": .string(target.value),
            ])
            row.unsigned = try encoder.encode(unsigned)
            let content = try decoder.decode(
                [String: AnyCodable].self, from: row.content)
            let prunedContent = EventRedactor.prunedContent(type: row.type, content: content)
            row.content = try encoder.encode(prunedContent)
            row.searchableText = Self.searchableText(
                type: row.type, content: prunedContent)
        }
    }

    // MARK: - State folding

    private func applyStateEvents(
        _ events: [MessageEvent], room: SDRoom
    ) throws {
        // Member rows for this room, fetched once when the batch carries
        // membership: per-event keyed fetches evaluate against every
        // stored member row (see mergeMemberProfiles), so bulk joins
        // stall the same way on large rooms.
        var members: [String: SDRoomMember]?
        if events.contains(where: { EventType(rawValue: $0.type) == .roomMember }) {
            let id = room.roomId
            members = Dictionary(
                uniqueKeysWithValues: try modelContext.fetch(
                    FetchDescriptor<SDRoomMember>(
                        predicate: #Predicate { $0.roomId == id }))
                    .map { ($0.key, $0) })
        }
        for event in events {
            if event.type == "m.space.child",
               let child = event.stateKey
            {
                try applyEdge(
                    owner: room.roomId, peer: child,
                    kind: .child, present: !event.content.isEmpty,
                    room: room)
                continue
            }
            if event.type == "m.space.parent",
               let parent = event.stateKey
            {
                if event.content.isEmpty {
                    try removeEdges(
                        owner: room.roomId, peer: parent,
                        kinds: [.parent, .canonicalParent])
                } else {
                    try applyEdge(
                        owner: room.roomId, peer: parent,
                        kind: .parent, present: true, room: room)
                    try applyEdge(
                        owner: room.roomId, peer: parent,
                        kind: .canonicalParent,
                        present: event.content["canonical"]?.boolValue == true,
                        room: room)
                }
                continue
            }
            if event.type == ImagePack.roomEventType,
               let packKey = event.stateKey
            {
                try applyImagePack(
                    stateKey: packKey, content: event.content, room: room)
                continue
            }
            if event.type == Self.rtcSlotEventType, let slotId = event.stateKey {
                try applyRTCSlot(slotId: slotId, content: event.content, room: room)
                continue
            }
            switch EventType(rawValue: event.type) {
            case .roomMember:
                let data = try encoder.encode(event.content)
                guard var content = try? decoder.decode(
                    MemberContent.self, from: data)
                else { continue }
                let subject = event.stateKey ?? event.sender.value
                // Profile-less leaves keep the stored profile so the
                // timeline still renders "Alice left".
                let key = "\(room.roomId)|\(subject)"
                if content.displayname == nil {
                    content.displayname = members?[key]?.displayname
                }
                if content.avatarUrl == nil {
                    content.avatarUrl = members?[key]?.avatarUrl
                }
                if let row = members?[key] {
                    row.membership = content.membership.rawValue
                    row.displayname = content.displayname
                    row.avatarUrl = content.avatarUrl
                    row.reason = content.reason
                    row.isDirect = content.isDirect
                } else {
                    let row = SDRoomMember(
                        roomId: room.roomId, userId: subject,
                        membership: content.membership.rawValue,
                        displayname: content.displayname,
                        avatarUrl: content.avatarUrl,
                        reason: content.reason,
                        isDirect: content.isDirect)
                    row.room = room
                    modelContext.insert(row)
                    members?[key] = row
                }
            case .roomName:
                room.name = event.content["name"]?.stringValue
            case .roomTopic:
                room.topic = event.content["topic"]?.stringValue
            case .roomAvatar:
                room.avatarURL = event.content["url"]?.stringValue
            case .roomEncryption:
                room.isEncrypted = true
            case .roomPowerLevels:
                room.powerLevelsContent = try encoder.encode(event.content)
            case .roomCanonicalAlias:
                room.canonicalAlias = event.content["alias"]?.stringValue
                room.altAliases = try encoder.encode(
                    event.content["alt_aliases"]?.arrayValue?
                        .compactMap(\.stringValue) ?? [])
            case .roomPinnedEvents:
                room.pinnedEventIds = try encoder.encode(
                    event.content["pinned"]?.arrayValue?
                        .compactMap(\.stringValue) ?? [])
            case .roomTombstone:
                room.successorRoomId =
                    event.content["replacement_room"]?.stringValue
            case .roomCreate:
                room.createEventSender = event.sender.value
                room.createEventContent = try encoder.encode(event.content)
                room.roomVersion = event.content["room_version"]?.stringValue ?? "1"
                room.isSpace = event.content["type"]?.stringValue == "m.space"
            default:
                break
            }
        }
    }

    /// Reconciles a room's stored image packs with its full current state,
    /// as fetched from the server. Sync only delivers a pack when it
    /// changes, so rooms synced before a pack existed (or before packs were
    /// stored) hold none until this runs. Packs missing from `state` are
    /// removed. Does nothing for rooms the store doesn't know.
    public func refreshImagePacks(roomId: RoomId, state: [MessageEvent]) throws {
        let id = roomId.value
        guard let room = try modelContext.fetch(
            FetchDescriptor<SDRoom>(predicate: #Predicate { $0.roomId == id })).first
        else { return }
        var current: Set<String> = []
        for event in state where event.type == ImagePack.roomEventType {
            guard let stateKey = event.stateKey, !event.content.isEmpty else { continue }
            current.insert(stateKey)
            try applyImagePack(stateKey: stateKey, content: event.content, room: room)
        }
        for row in try modelContext.fetch(
            FetchDescriptor<SDRoomImagePack>(predicate: #Predicate { $0.roomId == id }))
        where !current.contains(row.stateKey) {
            modelContext.delete(row)
        }
        try modelContext.save()
    }

    /// Upserts a room's image pack, or deletes it when its content was
    /// cleared.
    /// Store a slot fetched from the server for a room whose stored
    /// state predates slot persistence. Only fills a missing row, so
    /// state from sync always wins; empty content is ignored.
    public func adoptRTCSlot(
        roomId: RoomId, slotId: String, content: [String: AnyCodable]
    ) throws {
        guard !content.isEmpty else { return }
        let key = "\(roomId.value)|\(slotId)"
        guard try modelContext.fetch(
            FetchDescriptor<SDRoomRTCSlot>(predicate: #Predicate { $0.key == key })
        ).isEmpty else { return }
        let row = SDRoomRTCSlot(
            roomId: roomId.value, stateKey: slotId, content: try encoder.encode(content))
        // Attach to an existing room only: adopting must not create rooms.
        let id = roomId.value
        row.room = try modelContext.fetch(
            FetchDescriptor<SDRoom>(predicate: #Predicate { $0.roomId == id })).first
        modelContext.insert(row)
        try modelContext.save()
    }

    /// Record a slot this client just set on the server, ahead of its
    /// sync echo, so slot-dependent reads (call availability, MatrixRTC
    /// membership) see it at once. Overwrites the stored row; the echo
    /// carries the same content.
    public func recordSentRTCSlot(
        roomId: RoomId, slotId: String, content: [String: AnyCodable]
    ) throws {
        let id = roomId.value
        let room = try modelContext.fetch(
            FetchDescriptor<SDRoom>(predicate: #Predicate { $0.roomId == id })).first
        guard let room else {
            try adoptRTCSlot(roomId: roomId, slotId: slotId, content: content)
            return
        }
        try applyRTCSlot(slotId: slotId, content: content, room: room)
        try modelContext.save()
    }

    /// `m.rtc.slot` (MSC4143). Spelled out here because MatrixRTC sits
    /// above the store.
    static let rtcSlotEventType = "m.rtc.slot"

    /// Store or clear one slot. Empty (redacted or cleared) content
    /// removes the row: an absent slot is closed.
    private func applyRTCSlot(
        slotId: String, content: [String: AnyCodable], room: SDRoom
    ) throws {
        let key = "\(room.roomId)|\(slotId)"
        let existing = try modelContext.fetch(
            FetchDescriptor<SDRoomRTCSlot>(predicate: #Predicate { $0.key == key })).first
        if content.isEmpty {
            if let existing { modelContext.delete(existing) }
            return
        }
        let data = try encoder.encode(content)
        if let existing {
            existing.content = data
        } else {
            let row = SDRoomRTCSlot(roomId: room.roomId, stateKey: slotId, content: data)
            row.room = room
            modelContext.insert(row)
        }
    }

    private func applyImagePack(
        stateKey: String, content: [String: AnyCodable], room: SDRoom
    ) throws {
        let key = "\(room.roomId)|\(stateKey)"
        let existing = try modelContext.fetch(
            FetchDescriptor<SDRoomImagePack>(
                predicate: #Predicate { $0.key == key })).first
        if content.isEmpty {
            if let existing { modelContext.delete(existing) }
            return
        }
        let data = try encoder.encode(content)
        if let existing {
            existing.content = data
        } else {
            let row = SDRoomImagePack(
                roomId: room.roomId, stateKey: stateKey, content: data)
            row.room = room
            modelContext.insert(row)
        }
    }

    private func applyEdge(
        owner: String, peer: String, kind: SDEdgeKind, present: Bool,
        room: SDRoom?
    ) throws {
        let key = "\(owner)|\(kind.rawValue)|\(peer)"
        let existing = try modelContext.fetch(
            FetchDescriptor<SDRoomEdge>(
                predicate: #Predicate { $0.key == key })).first
        if present {
            if existing == nil {
                let edge = SDRoomEdge(
                    ownerRoomId: owner, peerRoomId: peer, kind: kind)
                edge.room = room
                modelContext.insert(edge)
            }
        } else if let existing {
            modelContext.delete(existing)
        }
    }

    private func removeEdges(
        owner: String, peer: String, kinds: [SDEdgeKind]
    ) throws {
        let kindsRaw = kinds.map(\.rawValue)
        let ownerId = owner
        let peerId = peer
        let rows = try modelContext.fetch(
            FetchDescriptor<SDRoomEdge>(
                predicate: #Predicate {
                    $0.ownerRoomId == ownerId && $0.peerRoomId == peerId
                }))
        for row in rows where kindsRaw.contains(row.kind) {
            modelContext.delete(row)
        }
    }

    private func applyStrippedState(
        _ events: [StrippedStateEvent], room: SDRoom
    ) throws {
        for event in events {
            switch EventType(rawValue: event.type) {
            case .roomName:
                room.name = event.content["name"]?.stringValue
            case .roomAvatar:
                if let url = event.content["url"]?.stringValue {
                    room.avatarURL = url
                }
            case .roomMember:
                if let membershipRaw = event.content["membership"]?.stringValue,
                   let membership = Membership(rawValue: membershipRaw)
                {
                    // Key by state key (the subject), not the sender.
                    let userId = event.stateKey
                    var content = MemberContent(
                        membership: membership,
                        displayname: event.content["displayname"]?.stringValue,
                        avatarUrl: event.content["avatar_url"]?.stringValue,
                        isDirect: event.content["is_direct"]?.boolValue)
                    let key = "\(room.roomId)|\(userId)"
                    if content.displayname == nil {
                        content.displayname = try modelContext.fetch(
                            FetchDescriptor<SDRoomMember>(
                                predicate: #Predicate { $0.key == key }))
                            .first?.displayname
                    }
                    if content.avatarUrl == nil {
                        content.avatarUrl = try modelContext.fetch(
                            FetchDescriptor<SDRoomMember>(
                                predicate: #Predicate { $0.key == key }))
                            .first?.avatarUrl
                    }
                    if let row = try modelContext.fetch(
                        FetchDescriptor<SDRoomMember>(
                            predicate: #Predicate { $0.key == key })).first
                    {
                        row.membership = content.membership.rawValue
                        row.displayname = content.displayname
                        row.avatarUrl = content.avatarUrl
                        row.isDirect = content.isDirect
                    } else {
                        let row = SDRoomMember(
                            roomId: room.roomId, userId: userId,
                            membership: content.membership.rawValue,
                            displayname: content.displayname,
                            avatarUrl: content.avatarUrl,
                            isDirect: content.isDirect)
                        row.room = room
                        modelContext.insert(row)
                    }
                }
            case .roomCreate:
                room.createEventSender = event.sender.value
                room.createEventContent = try encoder.encode(event.content)
                room.roomVersion = event.content["room_version"]?.stringValue ?? "1"
                room.isSpace = event.content["type"]?.stringValue == "m.space"
            default:
                break
            }
        }
    }

    private func applyEphemeral(
        _ events: [BasicEvent], room: SDRoom
    ) throws {
        // Typing is ephemeral-only and intentionally dropped.
        for event in events where EventType(rawValue: event.type) == .receipt {
            try ingestOwnReceipts(event, room: room)
        }
    }

    /// Fold our own `m.read` / `m.read.private` receipt timestamps into
    /// the read marker. Threaded receipts are skipped. Max-only.
    private func ingestOwnReceipts(
        _ event: BasicEvent, room: SDRoom
    ) throws {
        guard let selfId = localUser else { return }
        var latest: Int?
        for (_, receipt) in event.content {
            guard let kinds = receipt.objectValue else { continue }
            for kind in ["m.read", "m.read.private"] {
                guard
                    let entry = kinds[kind]?.objectValue?[selfId]?.objectValue,
                    entry["thread_id"] == nil,
                    let ts = entry["ts"]?.intValue
                else { continue }
                latest = max(latest ?? Int.min, ts)
            }
        }
        if let latest {
            room.readMarkerTs = max(room.readMarkerTs ?? Int.min, latest)
        }
    }

    private func applyRoomAccountData(
        _ events: [BasicEvent], room: SDRoom
    ) throws {
        for event in events {
            if event.type == EventType.fullyRead.rawValue,
               let id = event.content["event_id"]?.stringValue
            {
                try adoptFullyRead(id, room: room)
                continue
            }
            if event.type == "m.tag" {
                room.isFavourite =
                    event.content["tags"]?.objectValue?["m.favourite"] != nil
            } else {
                // Other room account data (e.g. hierarchy cache callers
                // write explicitly) is persisted verbatim.
                let key = "\(room.roomId)|\(event.type)"
                let data = try encoder.encode(event.content)
                if let row = try modelContext.fetch(
                    FetchDescriptor<SDRoomAccountData>(
                        predicate: #Predicate { $0.key == key })).first
                {
                    row.content = data
                } else {
                    let row = SDRoomAccountData(
                        roomId: room.roomId, type: event.type,
                        content: data)
                    row.room = room
                    modelContext.insert(row)
                }
            }
        }
    }

    /// Adopt a fully-read marker: the ID is authoritative; the timestamp
    /// only advances, resolving from stored events when present.
    private func adoptFullyRead(_ eventId: String, room: SDRoom) throws {
        room.fullyRead = eventId
        let id = eventId
        if let row = try modelContext.fetch(
            FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate { $0.eventId == id })).first
        {
            room.readMarkerTs = max(room.readMarkerTs ?? Int.min, row.ts)
        }
    }

    // MARK: - Unread precompute

    /// Recompute badge-driving counts onto the room row. Mirrors
    /// `RoomActor.effectiveUnreadCount` / `firstUnreadEventId`: edits and
    /// own messages never count. Count in the store and fetch only the first
    /// matching row instead of materializing and sorting the room's history.
    private func recomputeUnread(room: SDRoom) throws {
        let state = storeWriteSignposter.beginInterval(
            "recomputeUnread", id: storeWriteSignposter.makeSignpostID())
        var unreadCount = 0
        defer {
            storeWriteSignposter.endInterval(
                "recomputeUnread", state, "matching rows \(unreadCount)")
        }

        guard room.readMarkerTs != nil || room.fullyRead != nil else {
            room.effectiveUnread = room.unread
            room.firstUnreadEventId = nil
            return
        }

        let id = room.roomId
        let replacement = RelationType.replacement.rawValue
        var descriptor: FetchDescriptor<SDRoomEvent>
        if let marker = room.readMarkerTs {
            if let selfId = localUser {
                descriptor = FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate {
                        $0.roomId == id && $0.isMessageLike
                            && ($0.relType == nil || $0.relType != replacement)
                            && $0.sender != selfId && $0.ts > marker
                    })
            } else {
                descriptor = FetchDescriptor<SDRoomEvent>(
                    predicate: #Predicate {
                        $0.roomId == id && $0.isMessageLike
                            && ($0.relType == nil || $0.relType != replacement)
                            && $0.ts > marker
                    })
            }
        } else if let selfId = localUser {
            descriptor = FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate {
                    $0.roomId == id && $0.isMessageLike
                        && ($0.relType == nil || $0.relType != replacement)
                        && $0.sender != selfId
                })
        } else {
            descriptor = FetchDescriptor<SDRoomEvent>(
                predicate: #Predicate {
                    $0.roomId == id && $0.isMessageLike
                        && ($0.relType == nil || $0.relType != replacement)
                })
        }

        unreadCount = try modelContext.fetchCount(descriptor)
        descriptor.sortBy = [SortDescriptor(\.ts), SortDescriptor(\.eventId)]
        descriptor.fetchLimit = 1
        room.effectiveUnread = max(room.unread, unreadCount)
        room.firstUnreadEventId = try modelContext.fetch(descriptor).first?.eventId
    }
}

/// Sync-delta application. See `SyncDeltaSink`.
extension MatrixStoreWriter: SyncDeltaSink {}

/// Marker-heal pass support. See `MarkerHealingStore`.
extension MatrixStoreWriter: MarkerHealingStore {}

/// Ciphertext refresh for late-arriving keys. See `CiphertextStore`.
extension MatrixStoreWriter: CiphertextStore {
    public func knownRoomIds() async throws -> [RoomId] {
        try roomIds()
    }
}
#endif
