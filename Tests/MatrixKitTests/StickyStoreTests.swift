#if canImport(SwiftData)
import Foundation
import SwiftData
import Testing

import MatrixKitTesting
@testable import MatrixKit
import MatrixKitSwiftData

/// Persistence of MSC4354 ephemeral maps in the normalized store.
@Suite("Sticky event store")
@MainActor
struct StickyStoreTests {
    nonisolated static let room = RoomId(unchecked: "!room:x")

    private func makeStore() throws -> (MatrixStoreWriter, MatrixStoreReader) {
        let container = try MatrixStore.makeInMemory()
        return (MatrixStoreWriter(modelContainer: container),
                MatrixStoreReader(modelContainer: container))
    }

    private func delta(
        timeline: [MessageEvent] = [], sticky: [MessageEvent] = []
    ) -> SyncDelta {
        SyncDelta(
            nextBatch: BatchToken("s1"),
            joined: [Self.room: JoinedRoomDelta(timeline: timeline, sticky: sticky)])
    }

    private func winners(_ reader: MatrixStoreReader, now: Date = .now) throws -> [String] {
        try reader.stickyMap(roomId: Self.room, type: "m.rtc.member", now: now)
            .map(\.event.eventId.value)
    }

    // MARK: - Ingest

    struct IngestCase: Sendable, CustomTestStringConvertible {
        var name: String
        var timeline: [MessageEvent]
        var sticky: [MessageEvent]
        var expected: [String]
        var testDescription: String { name }
    }

    nonisolated static let ingestCases: [IngestCase] = [
        IngestCase(
            name: "sticky section", timeline: [], sticky: [stickyEvent("a")],
            expected: ["$a"]),
        IngestCase(
            name: "sticky events inside the timeline",
            timeline: [stickyEvent("a"), unreadMessage("m", ts: 1)], sticky: [],
            expected: ["$a"]),
        IngestCase(
            name: "newest per key across both sections",
            timeline: [stickyEvent("new", ts: 2_000)],
            sticky: [stickyEvent("old", ts: 1_000)],
            expected: ["$new"]),
        IngestCase(
            name: "one entry per sender",
            timeline: [],
            sticky: [stickyEvent("a"), stickyEvent("b", sender: "@bob:x")],
            expected: ["$a", "$b"]),
        IngestCase(
            name: "events without a sticky_key are ignored",
            timeline: [], sticky: [stickyEvent("a", stickyKey: nil)],
            expected: []),
        IngestCase(
            name: "redaction in the same delta ends stickiness",
            timeline: [redactionEvent("r", target: "a")], sticky: [stickyEvent("a")],
            expected: []),
    ]

    @Test("Deltas feed the ephemeral map", arguments: ingestCases)
    func ingest(_ c: IngestCase) async throws {
        let (writer, reader) = try makeStore()
        try await writer.apply(delta(timeline: c.timeline, sticky: c.sticky))
        #expect(try winners(reader) == c.expected)
    }

    @Test("Duplicate delivery across syncs keeps one entry")
    func duplicateDelivery() async throws {
        let (writer, reader) = try makeStore()
        try await writer.apply(delta(timeline: [stickyEvent("a")]))
        try await writer.apply(delta(sticky: [stickyEvent("a", remainingMs: 2_000_000)]))
        #expect(try winners(reader) == ["$a"])
    }

    @Test("A later redaction removes the entry")
    func laterRedaction() async throws {
        let (writer, reader) = try makeStore()
        try await writer.apply(delta(sticky: [stickyEvent("a")]))
        try await writer.apply(delta(timeline: [redactionEvent("r", target: "a")]))
        #expect(try winners(reader).isEmpty)
    }

    // MARK: - Expiry and membership

    @Test("Entries expire on read and are pruned from the store")
    func expiry() async throws {
        let (writer, reader) = try makeStore()
        try await writer.apply(delta(sticky: [stickyEvent("a", remainingMs: 60_000)]))
        let later = Date.now.addingTimeInterval(120)
        #expect(try winners(reader).count == 1)
        #expect(try winners(reader, now: later).isEmpty)
        try await writer.pruneExpiredStickyEvents(now: later)
        #expect(try winners(reader).isEmpty)
    }

    @Test("Leaving the room drops its ephemeral maps")
    func leaveDrops() async throws {
        let (writer, reader) = try makeStore()
        try await writer.apply(delta(sticky: [stickyEvent("a")]))
        try await writer.apply(SyncDelta(
            nextBatch: BatchToken("s2"), left: [Self.room: LeftRoomDelta()]))
        #expect(try winners(reader).isEmpty)
    }

    @Test("The map survives reopening an on-disk store")
    func survivesReload() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "sticky-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "store.sqlite")
        do {
            let writer = MatrixStoreWriter(modelContainer: try MatrixStore.makeContainer(at: file))
            try await writer.apply(delta(sticky: [stickyEvent("a")]))
        }
        let reader = MatrixStoreReader(modelContainer: try MatrixStore.makeContainer(at: file))
        #expect(try winners(reader) == ["$a"])
    }

    // MARK: - Late decryption

    @Test("Pending ciphertext joins the map once a late key decrypts it")
    func lateDecryption() async throws {
        let (writer, reader) = try makeStore()
        let cipher = stickyEvent(
            "a", type: "m.room.encrypted", stickyKey: nil,
            content: ["ciphertext": .string("…")])
        try await writer.apply(delta(sticky: [cipher]))
        #expect(try winners(reader).isEmpty)
        let pending = try await writer.encryptedEvents(roomId: Self.room)
        #expect(pending.map(\.eventId.value) == ["$a"])
        // Decryptors may return a copy without `sticky` (timeline rows do
        // not persist it); the stored row's own metadata must survive.
        let plain = MessageEvent(
            type: "m.rtc.member", eventId: EventId(unchecked: "$a"),
            sender: UserId(unchecked: "@alice:x"), originServerTs: 1_700_000_000_000,
            content: ["msc4354_sticky_key": .string("member1")])
        try await writer.replaceEvent(plain, roomId: Self.room)
        let entry = try #require(
            try reader.stickyMap(roomId: Self.room, type: "m.rtc.member").first)
        #expect(entry.event.sticky == StickyInfo(durationMs: 3_600_000))
        #expect(entry.key.stickyKey == "member1")
        // A repeat ciphertext delivery never regresses the decrypted row.
        try await writer.apply(delta(sticky: [cipher]))
        #expect(try winners(reader) == ["$a"])
    }

    @Test("Encryption info persists with the entry, including after late decryption")
    func encryptionInfoPersists() async throws {
        let (writer, reader) = try makeStore()
        let info = EventEncryptionInfo(
            sessionId: "s1", senderCurve25519: "CURVE", senderEd25519: "ED",
            isForwarded: false)
        var direct = stickyEvent("a")
        direct.encryptionInfo = info
        let pending = stickyEvent("b", sender: "@bob:x", type: "m.room.encrypted", stickyKey: nil)
        try await writer.apply(delta(sticky: [direct, pending]))
        var decrypted = MessageEvent(
            type: "m.rtc.member", eventId: EventId(unchecked: "$b"),
            sender: UserId(unchecked: "@bob:x"), originServerTs: 1_700_000_000_000,
            content: ["msc4354_sticky_key": .string("member1")])
        decrypted.encryptionInfo = info
        try await writer.replaceEvent(decrypted, roomId: Self.room)
        let entries = try reader.stickyMap(roomId: Self.room, type: "m.rtc.member")
        #expect(entries.map(\.event.eventId.value) == ["$a", "$b"])
        #expect(entries.allSatisfy { $0.event.encryptionInfo == info })
    }

    @Test("m.rtc.slot state is stored per slot ID and cleared by empty content")
    func rtcSlots() async throws {
        let (writer, reader) = try makeStore()
        func slotEvent(_ id: String, key: String, content: [String: AnyCodable]) -> MessageEvent {
            MessageEvent(
                type: "m.rtc.slot", eventId: EventId(unchecked: "$\(id)"),
                sender: UserId(unchecked: "@admin:x"), stateKey: key,
                originServerTs: 1, content: content)
        }
        let open: [String: AnyCodable] = [
            "status": .string("open"), "application": .object(["type": .string("m.call")]),
        ]
        try await writer.apply(SyncDelta(
            nextBatch: BatchToken("s1"),
            joined: [Self.room: JoinedRoomDelta(state: [
                slotEvent("s1", key: "m.call#room", content: open),
                slotEvent("s2", key: "m.call#other", content: open),
            ])]))
        #expect(try reader.rtcSlotContents(roomId: Self.room)["m.call#room"] == open)
        #expect(try reader.rtcSlotContents(roomId: Self.room).count == 2)
        // Timeline-embedded state folds too; empty content removes the slot.
        try await writer.apply(delta(timeline: [slotEvent("s3", key: "m.call#other", content: [:])]))
        #expect(try reader.rtcSlotContents(roomId: Self.room).keys.sorted() == ["m.call#room"])
    }

    @Test("Adopting a fetched slot fills only missing rows and creates no rooms")
    func adoptRTCSlot() async throws {
        let (writer, reader) = try makeStore()
        let open: [String: AnyCodable] = [
            "status": .string("open"), "application": .object(["type": .string("m.call")]),
        ]
        let closed: [String: AnyCodable] = ["status": .string("closed")]
        // Unknown room: the slot is stored, but no room row appears.
        try await writer.adoptRTCSlot(roomId: Self.room, slotId: "m.call#room", content: open)
        #expect(try reader.rtcSlotContents(roomId: Self.room)["m.call#room"] == open)
        #expect(try reader.roomDetail(Self.room) == nil)
        // An existing row (e.g. from sync) is never overwritten.
        try await writer.adoptRTCSlot(roomId: Self.room, slotId: "m.call#room", content: closed)
        #expect(try reader.rtcSlotContents(roomId: Self.room)["m.call#room"] == open)
        // Empty content is ignored.
        try await writer.adoptRTCSlot(roomId: Self.room, slotId: "m.call#other", content: [:])
        #expect(try reader.rtcSlotContents(roomId: Self.room)["m.call#other"] == nil)
    }

    @Test("A slot this client sent overwrites the stored row")
    func recordSentRTCSlot() async throws {
        let (writer, reader) = try makeStore()
        let closed: [String: AnyCodable] = ["status": .string("closed")]
        let open: [String: AnyCodable] = [
            "status": .string("open"), "application": .object(["type": .string("m.call")]),
        ]
        try await writer.apply(delta(sticky: []))  // creates the room row
        try await writer.recordSentRTCSlot(roomId: Self.room, slotId: "m.call#room", content: closed)
        try await writer.recordSentRTCSlot(roomId: Self.room, slotId: "m.call#room", content: open)
        #expect(try reader.rtcSlotContents(roomId: Self.room)["m.call#room"] == open)
    }

    @Test("Decrypted plaintext without a sticky_key leaves the map")
    func lateDecryptionWithoutKey() async throws {
        let (writer, reader) = try makeStore()
        try await writer.apply(delta(sticky: [stickyEvent(
            "a", type: "m.room.encrypted", stickyKey: nil)]))
        try await writer.replaceEvent(MessageEvent(
            type: "m.rtc.member", eventId: EventId(unchecked: "$a"),
            sender: UserId(unchecked: "@alice:x"), originServerTs: 1, content: [:]),
            roomId: Self.room)
        #expect(try winners(reader).isEmpty)
        #expect(try await writer.encryptedEvents(roomId: Self.room).isEmpty)
    }
}
#endif
