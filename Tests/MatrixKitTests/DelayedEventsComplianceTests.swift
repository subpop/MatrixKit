import Foundation
import Testing

import MatrixKitTesting
@testable import MatrixKit

/// Delayed events compliance (MSC4140, stable endpoints).
///
/// Exercised endpoints: `PUT /v3/rooms/{roomId}/delayed_event/{eventType}/{txnId}`,
/// `POST /v1/delayed_events/{delayId}/{action}`,
/// `GET /v1/delayed_events/{delayId}`, and the `m.delayed_events`
/// capability on `GET /v3/capabilities`.
@Suite("DelayedEventsCompliance")
struct DelayedEventsComplianceTests {
    static let room = RoomId(unchecked: "!room:test")

    private func client(_ harness: Harness) async -> DelayedEventsClient {
        let (_, session, transport) = await harness.messageClient()
        return DelayedEventsClient(transport: transport, session: session)
    }

    /// The `errcode` of a thrown Matrix error, or a marker for others.
    private func errcode(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch let error as MatrixError {
            switch error {
            case .serverError(let code, _, _): return code
            case .rateLimited: return "M_LIMIT_EXCEEDED"
            case .conflict: return "HTTP 409"
            default: return "\(error)"
            }
        } catch {
            return "\(error)"
        }
    }

    // MARK: - Scheduling

    struct ScheduleCase: Sendable, CustomTestStringConvertible {
        var name: String
        var stateKey: String?
        var stickyDurationMs: Int?
        var testDescription: String { name }
    }

    static let scheduleCases: [ScheduleCase] = [
        ScheduleCase(name: "message event", stateKey: nil, stickyDurationMs: nil),
        ScheduleCase(name: "state event", stateKey: "", stickyDurationMs: nil),
        ScheduleCase(name: "sticky message event", stateKey: nil, stickyDurationMs: 3_600_000),
    ]

    @Test("Scheduling sends the body fields and returns the delay ID", arguments: scheduleCases)
    func schedule(_ c: ScheduleCase) async throws {
        try await withHarness { harness in
            let delayed = await client(harness)
            let id = try await delayed.schedule(
                Self.room, eventType: "m.rtc.member",
                content: ["msc4354_sticky_key": AnyCodable.string("m1")],
                delayMs: 30_000, stateKey: c.stateKey, stickyDurationMs: c.stickyDurationMs)
            let record = try #require(await harness.world.stableDelayedEvent(id))
            #expect(record.roomId == Self.room.value)
            #expect(record.type == "m.rtc.member")
            #expect(record.delayMs == 30_000)
            #expect(record.stateKey == c.stateKey)
            #expect(record.stickyDurationMs == c.stickyDurationMs)
            #expect(record.content["msc4354_sticky_key"] == .string("m1"))
        }
    }

    struct RejectCase: Sendable, CustomTestStringConvertible {
        var name: String
        var delayMs: Int
        var stateKey: String?
        var stickyDurationMs: Int?
        var maxScheduled: Int
        var errcode: String
        var testDescription: String { name }
    }

    static let rejectCases: [RejectCase] = [
        RejectCase(name: "zero delay", delayMs: 0, maxScheduled: 10, errcode: "M_BAD_JSON"),
        RejectCase(
            name: "delay above max_delay_ms", delayMs: 86_400_001, maxScheduled: 10,
            errcode: "M_DELAY_TOO_LARGE"),
        RejectCase(
            name: "state_key with sticky_duration_ms", delayMs: 1_000, stateKey: "",
            stickyDurationMs: 60_000, maxScheduled: 10, errcode: "M_INVALID_PARAM"),
        RejectCase(
            name: "max_scheduled reached", delayMs: 1_000, maxScheduled: 0,
            errcode: "M_LIMIT_EXCEEDED"),
    ]

    @Test("Server rejections surface as Matrix errors", arguments: rejectCases)
    func rejections(_ c: RejectCase) async throws {
        try await withHarness { harness in
            await harness.world.setDelayedLimits(maxDelayMs: 86_400_000, maxScheduled: c.maxScheduled)
            let delayed = await client(harness)
            let code = await errcode {
                try await delayed.schedule(
                    Self.room, eventType: "m.rtc.member", content: [String: AnyCodable](),
                    delayMs: c.delayMs, stateKey: c.stateKey,
                    stickyDurationMs: c.stickyDurationMs)
            }
            #expect(code == c.errcode)
        }
    }

    // MARK: - Management and lookup

    @Test("Restart resets the timer; send finalises with an event ID")
    func restartThenSend() async throws {
        try await withHarness { harness in
            let delayed = await client(harness)
            let id = try await delayed.schedule(
                Self.room, eventType: "m.rtc.member", content: [String: AnyCodable](),
                delayMs: 30_000)
            let before = try await delayed.delayedEvent(id)
            #expect(before.scheduledSendTs == before.delayedSinceTs + 30_000)
            await harness.world.advanceDelayedClock(byMs: 10_000)
            try await delayed.perform(.restart, delayId: id)
            let restarted = try await delayed.delayedEvent(id)
            #expect(restarted.delayedSinceTs == before.delayedSinceTs + 10_000)
            #expect(restarted.finalised == nil)
            try await delayed.perform(.send, delayId: id)
            let sent = try await delayed.delayedEvent(id)
            #expect(sent.finalised?.eventId != nil)
            #expect(sent.scheduledSendTs == nil)
            #expect(sent.roomId == Self.room)
        }
    }

    struct ActionCase: Sendable, CustomTestStringConvertible {
        var name: String
        var first: DelayedEventsClient.Action
        var second: DelayedEventsClient.Action
        /// Expected errcode of the second action; nil for success.
        var errcode: String?
        var testDescription: String { name }
    }

    static let actionCases: [ActionCase] = [
        ActionCase(name: "cancel is idempotent", first: .cancel, second: .cancel, errcode: nil),
        ActionCase(name: "send is idempotent", first: .send, second: .send, errcode: nil),
        ActionCase(
            name: "restart after cancel conflicts", first: .cancel, second: .restart,
            errcode: "HTTP 409"),
        ActionCase(
            name: "cancel after send conflicts", first: .send, second: .cancel,
            errcode: "HTTP 409"),
        ActionCase(
            name: "send after cancel conflicts", first: .cancel, second: .send,
            errcode: "HTTP 409"),
    ]

    @Test("Repeated and conflicting actions follow MSC4140", arguments: actionCases)
    func actions(_ c: ActionCase) async throws {
        try await withHarness { harness in
            let delayed = await client(harness)
            let id = try await delayed.schedule(
                Self.room, eventType: "m.rtc.member", content: [String: AnyCodable](),
                delayMs: 30_000)
            try await delayed.perform(c.first, delayId: id)
            let code = await errcode { try await delayed.perform(c.second, delayId: id) }
            #expect(code == c.errcode)
        }
    }

    @Test("Unknown delay IDs are not found for every action and lookup")
    func unknownDelayId() async throws {
        try await withHarness { harness in
            let delayed = await client(harness)
            for action in DelayedEventsClient.Action.allCases {
                #expect(await errcode { try await delayed.perform(action, delayId: "nope") }
                    == "M_NOT_FOUND")
            }
            #expect(await errcode { _ = try await delayed.delayedEvent("nope") } == "M_NOT_FOUND")
        }
    }

    // MARK: - Capability

    struct CapabilityCase: Sendable, CustomTestStringConvertible {
        var name: String
        var json: String
        var supported: Bool
        var testDescription: String { name }
    }

    static let capabilityCases: [CapabilityCase] = [
        CapabilityCase(
            name: "advertised limits",
            json: #"{"capabilities":{"m.delayed_events":{"max_delay_ms":86400000,"max_scheduled":10}}}"#,
            supported: true),
        CapabilityCase(
            name: "a zero limit disables",
            json: #"{"capabilities":{"m.delayed_events":{"max_delay_ms":0,"max_scheduled":10}}}"#,
            supported: false),
        CapabilityCase(
            name: "absent capability disables",
            json: #"{"capabilities":{}}"#, supported: false),
        CapabilityCase(
            name: "malformed capability disables without failing the response",
            json: #"{"capabilities":{"m.delayed_events":"yes","m.change_password":{"enabled":false}}}"#,
            supported: false),
    ]

    @Test("m.delayed_events gates support", arguments: capabilityCases)
    func capability(_ c: CapabilityCase) throws {
        let caps = try JSONDecoder().decode(ServerCapabilities.self, from: Data(c.json.utf8))
        #expect(caps.supportsDelayedEvents == c.supported)
        if c.json.contains("m.change_password") {
            #expect(caps.canChangePassword == false)
        }
    }

    @Test("Capability round-trips through the harness endpoint")
    func capabilityFromServer() async throws {
        try await withHarness { harness in
            await harness.world.setDelayedLimits(maxDelayMs: 3_600_000, maxScheduled: 5)
            let (_, session, transport) = await harness.messageClient()
            let caps: ServerCapabilities = try await transport.send(
                .get, path: "/_matrix/client/v3/capabilities",
                accessToken: await session.accessToken)
            #expect(caps.delayedEvents == DelayedEventsCapability(
                maxDelayMs: 3_600_000, maxScheduled: 5))
        }
    }
}
