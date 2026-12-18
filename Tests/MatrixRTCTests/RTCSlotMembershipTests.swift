import Foundation
import Synchronization
import Testing
import MatrixKit
import MatrixKitTesting
@testable import MatrixRTC

/// MSC4143 membership lifecycle: request order, keep-alive, leaves, and
/// lost memberships.
@Suite("RTCSlotMembership")
struct RTCSlotMembershipTests {
    static let room = RoomId(unchecked: "!room:test")

    /// Records transport calls in order, with scripted failures.
    actor RecordingTransport: RTCMembershipTransport {
        enum Call: Hashable {
            case schedule(membership: String, code: String?, encrypted: Bool, delayMs: Int)
            case send(membership: String, memberId: String, code: String?, encrypted: Bool)
            case action(DelayedEventsClient.Action)
        }
        var calls: [Call] = []
        var scheduled = 0
        var failSends = false
        var actionError: MatrixError?

        func setFailSends(_ fail: Bool) { failSends = fail }
        func setActionError(_ error: MatrixError?) { actionError = error }

        private static func summary(_ content: [String: AnyCodable]) -> (String, String, String?) {
            let member = content["member"]?.objectValue
            return (
                member?["membership"]?.stringValue ?? "?",
                member?["id"]?.stringValue ?? "?",
                content["leave_reason"]?.objectValue?["code"]?.stringValue)
        }

        func sendMemberEvent(
            roomId: RoomId, content: [String: AnyCodable], encrypted: Bool, stickyDurationMs: Int
        ) throws {
            let (membership, id, code) = Self.summary(content)
            calls.append(.send(membership: membership, memberId: id, code: code, encrypted: encrypted))
            if failSends { throw MatrixError.serverError(code: "M_UNKNOWN", message: "down", retryAfter: nil) }
        }

        func scheduleMemberEvent(
            roomId: RoomId, content: [String: AnyCodable], encrypted: Bool,
            delayMs: Int, stickyDurationMs: Int
        ) -> String {
            let (membership, _, code) = Self.summary(content)
            calls.append(.schedule(membership: membership, code: code, encrypted: encrypted, delayMs: delayMs))
            scheduled += 1
            return "d\(scheduled)"
        }

        func performDelayedAction(_ action: DelayedEventsClient.Action, delayId: String) throws {
            calls.append(.action(action))
            if let actionError, action == .restart { throw actionError }
        }
    }

    /// A settable clock.
    final class TestClock: Sendable {
        private let date = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
        func advance(by seconds: TimeInterval) { date.withLock { $0.addTimeInterval(seconds) } }
        var now: Date { date.withLock { $0 } }
    }

    /// Keep-alive loops never fire; tests drive them directly.
    static let noLoops: RTCSlotMembership.Sleeper = { _ in throw CancellationError() }

    private func membership(
        _ transport: RecordingTransport, encrypted: Bool = true, clock: TestClock = TestClock(),
        delegation: RTCSlotMembership.Delegation? = nil,
        sleep: @escaping RTCSlotMembership.Sleeper = noLoops
    ) -> RTCSlotMembership {
        RTCSlotMembership(
            transport: transport, roomId: Self.room, slotId: CallApplication.slotId,
            application: CallApplication(intent: .audio).application, transports: nil,
            encrypted: encrypted, delegation: delegation, sleep: sleep, now: { clock.now })
    }

    // MARK: - Join

    @Test("Join schedules the delayed leave before sending the join", arguments: [true, false])
    func joinOrder(_ encrypted: Bool) async throws {
        let transport = RecordingTransport()
        let subject = membership(transport, encrypted: encrypted)
        let events = await subject.events()
        try await subject.join()
        let memberId = await subject.member.memberId
        #expect(await transport.calls == [
            .schedule(membership: "leave", code: "delayed_leave", encrypted: encrypted, delayMs: 20_000),
            .send(membership: "join", memberId: memberId, code: nil, encrypted: encrypted),
        ])
        #expect(await subject.state == .joined)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .joined(memberId: memberId))
    }

    @Test("A failed join cancels the delayed leave")
    func failedJoin() async throws {
        let transport = RecordingTransport()
        await transport.setFailSends(true)
        let subject = membership(transport)
        await #expect(throws: MatrixError.self) { try await subject.join() }
        #expect(await transport.calls.last == .action(.cancel))
        #expect(await subject.state == .ended)
    }

    @Test("Updates re-send the membership with the same member ID")
    func update() async throws {
        let transport = RecordingTransport()
        let subject = membership(transport)
        try await subject.join()
        try await subject.update(application: CallApplication(intent: .video).application)
        let memberId = await subject.member.memberId
        #expect(await transport.calls.last
            == .send(membership: "join", memberId: memberId, code: nil, encrypted: true))
        #expect(await subject.member.application.flatMap(CallApplication.init)?.intent == .video)
    }

    // MARK: - Leave

    @Test("Leaving sends the leave, then cancels the delayed leave")
    func leave() async throws {
        let transport = RecordingTransport()
        let subject = membership(transport)
        let events = await subject.events()
        try await subject.join()
        try await subject.leave()
        let memberId = await subject.member.memberId
        #expect(Array(await transport.calls.suffix(2)) == [
            .send(membership: "leave", memberId: memberId, code: "leave", encrypted: true),
            .action(.cancel),
        ])
        var received: [RTCMembershipEvent] = []
        for await event in events { received.append(event) }
        #expect(received == [.joined(memberId: memberId), .left(memberId: memberId, code: "leave")])
    }

    @Test("If the explicit leave fails, the delayed leave is sent now")
    func leaveFallback() async throws {
        let transport = RecordingTransport()
        let subject = membership(transport)
        try await subject.join()
        await transport.setFailSends(true)
        await #expect(throws: MatrixError.self) { try await subject.leave() }
        #expect(await transport.calls.last == .action(.send))
        #expect(await subject.state == .ended)
    }

    struct ForcedCase: Sendable, CustomTestStringConvertible {
        var name: String
        var joinable: Bool
        var roomEncrypted: Bool
        var leaves: Bool
        var testDescription: String { name }
    }

    static let forcedCases: [ForcedCase] = [
        ForcedCase(name: "slot still joinable", joinable: true, roomEncrypted: true, leaves: false),
        ForcedCase(name: "slot closed", joinable: false, roomEncrypted: true, leaves: true),
        ForcedCase(
            name: "room encryption changed under the membership", joinable: true,
            roomEncrypted: false, leaves: true),
    ]

    @Test("Slot changes force a slot_closed leave", arguments: forcedCases)
    func forcedLeave(_ c: ForcedCase) async throws {
        let transport = RecordingTransport()
        let subject = membership(transport, encrypted: true)
        try await subject.join()
        let session = RTCSessionState(
            slotId: CallApplication.slotId, slot: nil, isJoinable: c.joinable, members: [],
            unknownMembershipSenders: [], nextExpiry: nil)
        await subject.slotDidChange(session, roomIsEncrypted: c.roomEncrypted)
        #expect((await subject.state == .ended) == c.leaves)
        if c.leaves {
            let leaveSend = await transport.calls.first {
                if case .send(membership: "leave", _, _, _) = $0 { return true }
                return false
            }
            if case .send(_, _, let code, _)? = leaveSend {
                #expect(code == "slot_closed")
            } else {
                Issue.record("expected a leave event")
            }
        }
    }

    // MARK: - Keep-alive and lost memberships

    @Test("Not-found on restart means the membership is lost")
    func restartNotFound() async throws {
        let transport = RecordingTransport()
        let subject = membership(transport)
        try await subject.join()
        await transport.setActionError(.serverError(code: "M_NOT_FOUND", message: "", retryAfter: nil))
        await subject.restartDelayedLeave()
        #expect(await subject.state == .ended)
    }

    @Test("A conflict on restart (already sent or cancelled) means the membership is lost")
    func restartConflict() async throws {
        let transport = RecordingTransport()
        let subject = membership(transport)
        let events = await subject.events()
        try await subject.join()
        await transport.setActionError(.conflict(code: nil, message: nil))
        await subject.restartDelayedLeave()
        #expect(await subject.state == .ended)
        var received: [RTCMembershipEvent] = []
        for await event in events { received.append(event) }
        let memberId = await subject.member.memberId
        #expect(received.last == .lost(
            memberId: memberId, reason: "Delayed leave already sent or cancelled"))
    }

    @Test("Restart failures are tolerated until the leave delay passes")
    func restartWindow() async throws {
        let transport = RecordingTransport()
        let clock = TestClock()
        let subject = membership(transport, clock: clock)
        try await subject.join()
        await transport.setActionError(.serverError(code: "M_UNKNOWN", message: "", retryAfter: nil))
        clock.advance(by: 10)
        await subject.restartDelayedLeave()
        #expect(await subject.state == .joined)
        clock.advance(by: 10)
        await subject.restartDelayedLeave()
        #expect(await subject.state == .ended)
    }

    @Test("A successful restart resets the window")
    func restartResets() async throws {
        let transport = RecordingTransport()
        let clock = TestClock()
        let subject = membership(transport, clock: clock)
        try await subject.join()
        clock.advance(by: 15)
        await subject.restartDelayedLeave()
        await transport.setActionError(.serverError(code: "M_UNKNOWN", message: "", retryAfter: nil))
        clock.advance(by: 15)
        await subject.restartDelayedLeave()
        #expect(await subject.state == .joined)
    }

    @Test("Refresh failures are tolerated until the membership would expire")
    func refreshWindow() async throws {
        let transport = RecordingTransport()
        let clock = TestClock()
        let subject = membership(transport, clock: clock)
        try await subject.join()
        await transport.setFailSends(true)
        clock.advance(by: 50 * 60)
        await subject.refreshMembership()
        #expect(await subject.state == .joined)
        clock.advance(by: 10 * 60)
        await subject.refreshMembership()
        #expect(await subject.state == .ended)
    }

    @Test("The keep-alive loop restarts the delayed leave on its interval")
    func keepAliveLoop() async throws {
        let transport = RecordingTransport()
        let intervals = Mutex<[Duration]>([])
        let subject = membership(transport, sleep: { interval in
            let count = intervals.withLock { $0.append(interval); return $0.count }
            // Let a few iterations run, then park until cancelled.
            if count > 6 { try await Task.sleep(for: .seconds(3600)) }
        })
        try await subject.join()
        await waitUntil("three restarts") {
            await transport.calls.filter { $0 == .action(.restart) }.count >= 3
        }
        try await subject.leave()
        #expect(intervals.withLock { $0 }.contains(.seconds(8)))
        #expect(intervals.withLock { $0 }.contains(.seconds(50 * 60)))
    }

    // MARK: - Delegation (MSC4195)

    @Test("A delegated leave uses the long delay and skips client restarts")
    func delegated() async throws {
        let transport = RecordingTransport()
        let delegated = Mutex<[String]>([])
        let intervals = Mutex<[Duration]>([])
        let subject = membership(
            transport,
            delegation: .init { memberId, delayId in
                delegated.withLock { $0.append("\(memberId)|\(delayId)") }
            },
            sleep: { interval in
                intervals.withLock { $0.append(interval) }
                throw CancellationError()
            })
        try await subject.join()
        let memberId = await subject.member.memberId
        #expect(await transport.calls == [
            .schedule(membership: "leave", code: "delayed_leave", encrypted: true, delayMs: 3_600_000),
            .send(membership: "join", memberId: memberId, code: nil, encrypted: true),
        ])
        #expect(delegated.withLock { $0 } == ["\(memberId)|d1"])
        #expect(await subject.isDelegated)
        // Only the refresh timer runs; the homeserver restarts the leave.
        await waitUntil("refresh timer started") { !intervals.withLock { $0 }.isEmpty }
        #expect(intervals.withLock { $0 } == [.seconds(50 * 60)])
    }

    @Test("A refused delegation falls back to a short client-restarted leave")
    func delegationFallback() async throws {
        let transport = RecordingTransport()
        let subject = membership(transport, delegation: .init { _, _ in
            throw MatrixError.serverError(code: "M_INVALID_PARAM", message: "", retryAfter: nil)
        })
        try await subject.join()
        #expect(Array(await transport.calls.suffix(2)) == [
            .schedule(membership: "leave", code: "delayed_leave", encrypted: true, delayMs: 20_000),
            .action(.cancel),
        ])
        #expect(await subject.leaveDelayId == "d2")
        #expect(await !subject.isDelegated)
    }

    @Test("The delegated delay is capped by the server maximum", arguments: [
        (Int?.none, 3_600_000), (Int?.some(86_400_000), 3_600_000), (Int?.some(600_000), 600_000),
    ])
    func delegatedDelayCap(_ maxDelayMs: Int?, _ expected: Int) {
        #expect(RTCSlotMembership.Delegation.cappedDelay(maxDelayMs: maxDelayMs) == expected)
    }

    @Test("Timing respects the server's maximum delay", arguments: [
        (Int?.none, 20_000), (Int?.some(60_000), 20_000), (Int?.some(5_000), 5_000),
    ])
    func cappedTiming(_ maxDelayMs: Int?, _ expected: Int) {
        let timing = RTCSlotMembership.Timing.capped(maxDelayMs: maxDelayMs)
        #expect(timing.leaveDelayMs == expected)
        #expect(timing.restartInterval < .milliseconds(expected))
    }

    // MARK: - Real endpoints

    @Test("Against the harness, the delayed leave and join use the stable endpoints")
    func harnessEndpoints() async throws {
        try await withHarness { harness in
            let client = await MatrixClient.restore(
                homeserver: await harness.baseURL, userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"), accessToken: "harness-token-alice")
            let subject = RTCSlotMembership(
                transport: client, roomId: Self.room, slotId: CallApplication.slotId,
                application: CallApplication().application, transports: nil, encrypted: false,
                sleep: Self.noLoops)
            try await subject.join()
            let delayId = try #require(await subject.leaveDelayId)
            try await subject.leave()
            #expect(await subject.leaveDelayId == nil)
            let puts = await harness.requests.filter { $0.method == "PUT" }
            #expect(puts.map { $0.path.contains("/delayed_event/") } == [true, false, false])
            #expect(puts.allSatisfy { $0.path.contains("m.rtc.member") })
            #expect(puts.dropFirst().allSatisfy { $0.query["org.matrix.msc4354.sticky_duration_ms"] == "3600000" })
            #expect(await harness.world.stableDelayedEvent(delayId)?.outcome == "cancelled")
            #expect(await harness.world.stableDelayedEvent(delayId)?.stickyDurationMs == 3_600_000)
            try? await client.transport.shutdown()
        }
    }
}
