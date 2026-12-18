import Foundation
import Testing

import MatrixKitTesting
@testable import MatrixKit

@Suite("Sticky events (MSC4354)")
struct StickyEventTests {
    /// The `/sync` `sticky.events` example from MSC4354, with the unstable
    /// names servers use until a spec release (see `StickyEvents`).
    static let wire = #"""
        {
          "event_id": "$s1",
          "sender": "@bob:example.com",
          "type": "m.rtc.member",
          "msc4354_sticky": { "duration_ms": 300000 },
          "origin_server_ts": 1757920341020,
          "content": { "msc4354_sticky_key": "LAPTOPXX123" },
          "unsigned": { "msc4354_sticky_duration_ttl_ms": 258113 }
        }
        """#

    @Test("Decodes the top-level sticky object and remaining duration")
    func decodesSticky() throws {
        let event = try JSONDecoder().decode(MessageEvent.self, from: Data(Self.wire.utf8))
        #expect(event.sticky == StickyInfo(durationMs: 300_000))
        #expect(event.stickyDurationRemainingMs == 258_113)
        #expect(event.stickyKey == "LAPTOPXX123")
    }

    @Test("Coding keys use the StickyEvents wire names")
    func codingKeysMatchStickyEvents() throws {
        let event = try JSONDecoder().decode(MessageEvent.self, from: Data(Self.wire.utf8))
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any]
        #expect(encoded?[StickyEvents.eventField] != nil)

        let room = JoinedRoomSync(sticky: StickyChunk(events: [event]))
        let encodedRoom = try JSONSerialization.jsonObject(with: JSONEncoder().encode(room)) as? [String: Any]
        #expect(encodedRoom?[StickyEvents.syncSection] != nil)
    }

    @Test("Round-trips through Codable")
    func roundTrips() throws {
        let event = try JSONDecoder().decode(MessageEvent.self, from: Data(Self.wire.utf8))
        let data = try JSONEncoder().encode(event)
        #expect(try JSONDecoder().decode(MessageEvent.self, from: data) == event)
    }

    @Test("Non-sticky events decode with no sticky metadata")
    func nonSticky() throws {
        let json = #"""
            {"event_id":"$m1","sender":"@a:x","type":"m.room.message",
             "origin_server_ts":1,"content":{"body":"hi"}}
            """#
        let event = try JSONDecoder().decode(MessageEvent.self, from: Data(json.utf8))
        #expect(event.sticky == nil)
        #expect(event.stickyDurationRemainingMs == nil)
        #expect(event.stickyKey == nil)
    }

    @Test("Remaining duration requires a positive JSON integer", arguments: [
        AnyCodable.int(0), .int(-5), .string("258113"), .double(1.5), .null,
    ])
    func remainingRejectsInvalid(_ value: AnyCodable) {
        let event = MessageEvent(
            type: "m.rtc.member", eventId: EventId(unchecked: "$s1"),
            sender: UserId(unchecked: "@a:x"), originServerTs: 1,
            content: [:], unsigned: ["msc4354_sticky_duration_ttl_ms": value],
            sticky: StickyInfo(durationMs: 60_000))
        #expect(event.stickyDurationRemainingMs == nil)
    }

    // MARK: - /sync

    static func syncPayload(sticky: String?) -> String {
        let stickySection = sticky.map { #","msc4354_sticky":\#($0)"# } ?? ""
        return #"""
            {"next_batch":"s2","rooms":{"join":{"!r:x":{
              "timeline":{"events":[{"event_id":"$t1","sender":"@a:x",
                "type":"m.room.message","origin_server_ts":5,"content":{"body":"hi"}}]}
              \#(stickySection)
            }}}}
            """#
    }

    @Test("Parser surfaces the joined-room sticky section")
    func parsesStickySection() throws {
        let json = Self.syncPayload(sticky: #"{"events":[\#(Self.wire)]}"#)
        let response = try JSONDecoder().decode(SyncResponse.self, from: Data(json.utf8))
        let room = try #require(SyncResponseParser.parse(response).joined[RoomId(unchecked: "!r:x")])
        #expect(room.sticky.map(\.eventId.value) == ["$s1"])
        #expect(room.sticky.first?.stickyDurationRemainingMs == 258_113)
        #expect(room.timeline.map(\.eventId.value) == ["$t1"])
    }

    @Test("Absent or empty sticky sections parse as no sticky events", arguments: [
        nil, "{}", #"{"events":[]}"#,
    ])
    func absentStickySection(_ sticky: String?) throws {
        let json = Self.syncPayload(sticky: sticky)
        let response = try JSONDecoder().decode(SyncResponse.self, from: Data(json.utf8))
        let room = try #require(SyncResponseParser.parse(response).joined[RoomId(unchecked: "!r:x")])
        #expect(room.sticky.isEmpty)
        #expect(room.timeline.count == 1)
    }

    @Test("Crypto hooks decrypt sticky events alongside the timeline")
    func hooksDecryptSticky() async throws {
        let room = RoomId(unchecked: "!r:x")
        let encrypted = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$s1"),
            sender: UserId(unchecked: "@a:x"), originServerTs: 1,
            content: ["ciphertext": .string("…")],
            sticky: StickyInfo(durationMs: 3_600_000))
        let delta = SyncDelta(
            nextBatch: BatchToken("s2"),
            joined: [room: JoinedRoomDelta(sticky: [encrypted])])
        let hooks = SyncCryptoHooks(decryptRoomEvent: { event, _ in
            var clear = event
            clear.type = "m.rtc.member"
            clear.content = ["msc4354_sticky_key": .string("m1")]
            return clear
        })
        let result = await applySyncCryptoHooks(hooks, to: delta)
        let sticky = try #require(result.joined[room]?.sticky.first)
        #expect(sticky.type == "m.rtc.member")
        #expect(sticky.stickyKey == "m1")
        #expect(sticky.sticky == StickyInfo(durationMs: 3_600_000))
    }

    // MARK: - Sliding sync (MSC4480, unstable)

    struct SlidingCase: Sendable, CustomTestStringConvertible {
        var name: String
        /// Top-level `rooms` map entries (raw JSON object body).
        var rooms: String
        /// `rooms` map of the sticky events extension (raw JSON).
        var stickyRooms: String
        /// Expected sticky event IDs per room ID.
        var expected: [String: [String]]
        var testDescription: String { name }
    }

    static let slidingCases: [SlidingCase] = [
        SlidingCase(
            name: "room only in the extension still gets a delta",
            rooms: "",
            stickyRooms: #""!r:x": {"events": [\#(wire)]}"#,
            expected: ["!r:x": ["$s1"]]),
        SlidingCase(
            name: "sticky events merge into a room with a timeline",
            rooms: #""!r:x": {"timeline": [{"event_id":"$t1","sender":"@a:x","type":"m.room.message","origin_server_ts":5,"content":{}}]}"#,
            stickyRooms: #""!r:x": {"events": [\#(wire)]}"#,
            expected: ["!r:x": ["$s1"]]),
        SlidingCase(
            name: "the same event in timeline and extension is surfaced in both",
            rooms: #""!r:x": {"timeline": [\#(wire)]}"#,
            stickyRooms: #""!r:x": {"events": [\#(wire)]}"#,
            expected: ["!r:x": ["$s1"]]),
        SlidingCase(
            name: "a malformed event is skipped without dropping the rest",
            rooms: "",
            stickyRooms: #""!r:x": {"events": [{"type": "m.rtc.member"}, \#(wire)]}"#,
            expected: ["!r:x": ["$s1"]]),
        SlidingCase(
            name: "rooms with a non-joined membership are ignored",
            rooms: #""!r:x": {"membership": "leave"}"#,
            stickyRooms: #""!r:x": {"events": [\#(wire)]}"#,
            expected: [:]),
        SlidingCase(
            name: "an empty events list yields no delta",
            rooms: "",
            stickyRooms: #""!r:x": {"events": []}"#,
            expected: [:]),
    ]

    @Test("Sliding sync sticky extension parses into JoinedRoomDelta.sticky",
          arguments: slidingCases)
    func slidingStickyEvents(_ c: SlidingCase) throws {
        let json = #"""
            {"pos": "7", "rooms": {\#(c.rooms)},
             "extensions": {"\#(StickyEventsExtension.name)": {"rooms": {\#(c.stickyRooms)}}}}
            """#
        let response = try JSONDecoder().decode(SlidingSyncResponse.self, from: Data(json.utf8))
        let delta = SlidingSyncResponseParser.parse(response)
        let sticky = delta.joined.compactMapValues { room in
            room.sticky.isEmpty ? nil : room.sticky.map(\.eventId.value)
        }
        #expect(Dictionary(uniqueKeysWithValues: sticky.map { ($0.key.value, $0.value) })
            == c.expected)
        if let event = delta.joined[RoomId(unchecked: "!r:x")]?.sticky.first {
            #expect(event.stickyDurationRemainingMs == 258_113)
        }
    }

    // MARK: - Send

    @Test("sendEvent adds sticky_duration_ms only when requested", arguments: [
        Int?.some(3_600_000), nil,
    ])
    func sendStickyQuery(_ duration: Int?) async throws {
        try await withHarness { harness in
            let (messages, _, _) = await harness.messageClient()
            _ = try await messages.sendEvent(
                RoomId(unchecked: "!room:test"), eventType: "m.rtc.member",
                content: ["msc4354_sticky_key": AnyCodable.string("m1")],
                stickyDurationMs: duration)
            let sends = await harness.requests.filter {
                $0.method == "PUT" && $0.path.contains("/send/")
            }
            #expect(sends.count == 1)
            #expect(sends.first?.query["org.matrix.msc4354.sticky_duration_ms"] == duration.map { "\($0)" })
        }
    }
}
