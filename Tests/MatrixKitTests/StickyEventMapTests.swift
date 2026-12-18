import Foundation
import Testing

import MatrixKitTesting
@testable import MatrixKit

/// MSC4354 ephemeral map resolution: deterministic tie-breaks, local
/// expiry, and entry eligibility.
@Suite("StickyEventMap")
struct StickyEventMapTests {
    static let room = RoomId(unchecked: "!room:x")
    static let received = Date(timeIntervalSince1970: 1_700_000_000)

    static func entry(_ event: MessageEvent) throws -> StickyMapEntry {
        try #require(StickyMapEntry(event: event, roomId: room, receivedAt: received))
    }

    // MARK: - Tie-breaks

    struct TieCase: Sendable, CustomTestStringConvertible {
        var name: String
        var events: [MessageEvent]
        var winner: String
        var testDescription: String { name }
    }

    static let tieCases: [TieCase] = [
        TieCase(
            name: "later origin_server_ts wins at equal duration",
            events: [stickyEvent("a", ts: 1_000), stickyEvent("b", ts: 2_000)],
            winner: "$b"),
        TieCase(
            name: "longer duration wins: highest ts + duration_ms",
            events: [
                stickyEvent("a", ts: 2_000, durationMs: 60_000),
                stickyEvent("b", ts: 1_000, durationMs: 3_600_000),
            ],
            winner: "$b"),
        TieCase(
            name: "same-millisecond tie breaks on the highest event ID",
            events: [stickyEvent("B", ts: 1_000), stickyEvent("A", ts: 1_000)],
            winner: "$B"),
        TieCase(
            name: "event ID comparison is bytewise, so lowercase sorts above uppercase",
            events: [stickyEvent("a", ts: 1_000), stickyEvent("Z", ts: 1_000)],
            winner: "$a"),
        TieCase(
            name: "overflowing ts + duration saturates instead of trapping",
            events: [
                stickyEvent("a", ts: .max, durationMs: .max),
                stickyEvent("b", ts: 1_000),
            ],
            winner: "$a"),
    ]

    @Test("Resolution picks the MSC4354 winner in any arrival order", arguments: tieCases)
    func tieBreaks(_ c: TieCase) throws {
        let entries = try c.events.map(Self.entry)
        for order in [entries, entries.reversed()] {
            let map = StickyEventMap.resolve(order, now: Self.received)
            #expect(map.count == 1)
            #expect(map.values.first?.event.eventId.value == c.winner)
        }
    }

    @Test("Distinct senders, types, and sticky keys are distinct entries")
    func distinctKeys() throws {
        let events = [
            stickyEvent("a"),
            stickyEvent("b", sender: "@bob:x"),
            stickyEvent("c", type: "m.other"),
            stickyEvent("d", stickyKey: "member2"),
        ]
        let map = StickyEventMap.resolve(try events.map(Self.entry), now: Self.received)
        #expect(map.count == 4)
    }

    @Test("Expired entries never win, even over older live ones")
    func expiryExcludes() throws {
        let newer = try Self.entry(stickyEvent("new", ts: 2_000, remainingMs: 1_000))
        let older = try Self.entry(stickyEvent("old", ts: 1_000, remainingMs: 60_000))
        let later = Self.received.addingTimeInterval(10)
        #expect(StickyEventMap.resolve([newer, older], now: Self.received)
            .values.first?.event.eventId.value == "$new")
        #expect(StickyEventMap.resolve([newer, older], now: later)
            .values.first?.event.eventId.value == "$old")
        #expect(StickyEventMap.resolve([newer], now: later).isEmpty)
    }

    // MARK: - Eligibility

    struct EligibilityCase: Sendable, CustomTestStringConvertible {
        var name: String
        var event: MessageEvent
        var eligible: Bool
        var testDescription: String { name }
    }

    static let eligibilityCases: [EligibilityCase] = [
        EligibilityCase(name: "sticky with key", event: stickyEvent("a"), eligible: true),
        EligibilityCase(
            name: "no sticky_key", event: stickyEvent("a", stickyKey: nil), eligible: false),
        EligibilityCase(
            name: "no remaining duration (expired)",
            event: stickyEvent("a", remainingMs: nil), eligible: false),
        EligibilityCase(
            name: "zero duration_ms", event: stickyEvent("a", durationMs: 0), eligible: false),
        EligibilityCase(
            name: "still ciphertext",
            event: stickyEvent("a", type: "m.room.encrypted"), eligible: false),
    ]

    @Test("Only decrypted, currently sticky, keyed events form entries",
          arguments: eligibilityCases)
    func eligibility(_ c: EligibilityCase) {
        let entry = StickyMapEntry(event: c.event, roomId: Self.room, receivedAt: Self.received)
        #expect((entry != nil) == c.eligible)
    }

    @Test("Expiry is local receipt time plus the remaining duration")
    func expiryFromRemaining() throws {
        let entry = try Self.entry(stickyEvent("a", remainingMs: 90_000))
        #expect(entry.expiresAt == Self.received.addingTimeInterval(90))
        #expect(entry.key == StickyMapKey(
            roomId: Self.room, sender: UserId(unchecked: "@alice:x"),
            type: "m.rtc.member", stickyKey: "member1"))
    }
}
