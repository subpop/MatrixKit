import Foundation
import MatrixKit

/// How a membership reaches the homeserver: sticky `m.rtc.member`
/// events and its delayed "dead man's switch" leave. `MatrixClient`
/// conforms; tests substitute a recorder.
public protocol RTCMembershipTransport: Sendable {
    /// Send `m.rtc.member` content as a sticky event, Megolm-encrypted
    /// when `encrypted`.
    func sendMemberEvent(
        roomId: RoomId, content: [String: AnyCodable], encrypted: Bool,
        stickyDurationMs: Int
    ) async throws
    /// Schedule `m.rtc.member` content as a sticky delayed event.
    /// Returns the `delay_id`.
    func scheduleMemberEvent(
        roomId: RoomId, content: [String: AnyCodable], encrypted: Bool,
        delayMs: Int, stickyDurationMs: Int
    ) async throws -> String
    /// Apply a delayed-event action.
    func performDelayedAction(_ action: DelayedEventsClient.Action, delayId: String) async throws
    /// Get ready to encrypt member events in an encrypted room (share the
    /// room key with current members), so the first sends don't wait on
    /// it. Best effort: the sends prepare again if this fails.
    func prepareEncryption(roomId: RoomId) async
}

extension RTCMembershipTransport {
    public func prepareEncryption(roomId: RoomId) async {}
}

extension MatrixClient: RTCMembershipTransport {
    public func sendMemberEvent(
        roomId: RoomId, content: [String: AnyCodable], encrypted: Bool,
        stickyDurationMs: Int
    ) async throws {
        if encrypted {
            _ = try await sendEncryptedContent(
                roomId, content, eventType: RTCIdentifier.memberEventType,
                stickyDurationMs: stickyDurationMs)
        } else {
            _ = try await messages.sendEvent(
                roomId, eventType: RTCIdentifier.memberEventType, content: content,
                stickyDurationMs: stickyDurationMs)
        }
    }

    public func scheduleMemberEvent(
        roomId: RoomId, content: [String: AnyCodable], encrypted: Bool,
        delayMs: Int, stickyDurationMs: Int
    ) async throws -> String {
        if encrypted {
            return try await scheduleEncryptedDelayedEvent(
                roomId, content, eventType: RTCIdentifier.memberEventType,
                delayMs: delayMs, stickyDurationMs: stickyDurationMs)
        }
        return try await delayedEvents.schedule(
            roomId, eventType: RTCIdentifier.memberEventType, content: content,
            delayMs: delayMs, stickyDurationMs: stickyDurationMs)
    }

    public func performDelayedAction(
        _ action: DelayedEventsClient.Action, delayId: String
    ) async throws {
        try await delayedEvents.perform(action, delayId: delayId)
    }

    public func prepareEncryption(roomId: RoomId) async {
        guard let members = try? await rooms.joinedMembers(roomId) else { return }
        try? await roomCrypto.ensureShared(
            roomId: roomId, users: Array(members.keys), excludingDevice: deviceId)
    }
}

/// Lifecycle events of one membership.
public enum RTCMembershipEvent: Hashable, Sendable {
    /// The join event was sent.
    case joined(memberId: String)
    /// The membership ended without `leave()`: the delayed leave fired
    /// (e.g. after a connectivity gap) or keeping it alive failed. Join
    /// again for a new membership; member IDs are never reused.
    case lost(memberId: String, reason: String)
    /// The member left: by request, or forced (slot closed or
    /// encryption changed).
    case left(memberId: String, code: String)
}

/// One join of one slot by this device (MSC4143 membership lifecycle).
///
/// `join()` first schedules a delayed leave, then sends the sticky join,
/// so a client that vanishes mid-join still leaves. While joined, the
/// delayed leave is restarted well inside its delay and the membership
/// is re-sent well before its stickiness ends. `leave()` sends an
/// explicit leave and cancels the delayed one. In encrypted rooms every
/// member event, including the delayed leave, is Megolm-encrypted.
public actor RTCSlotMembership {
    /// Timing knobs; the defaults follow MSC4143's recommendations.
    public struct Timing: Sendable {
        /// Stickiness of member events (recommended: one hour).
        public var stickyDurationMs: Int
        /// Re-send the membership this long after the previous send,
        /// leaving headroom before stickiness ends.
        public var refreshInterval: Duration
        /// Delay of the dead man's switch (MSC4143 suggests 15–30 s).
        public var leaveDelayMs: Int
        /// How often to restart the delayed leave while joined.
        public var restartInterval: Duration

        public init(
            stickyDurationMs: Int = 3_600_000,
            refreshInterval: Duration = .seconds(50 * 60),
            leaveDelayMs: Int = 20_000,
            restartInterval: Duration = .seconds(8)
        ) {
            self.stickyDurationMs = stickyDurationMs
            self.refreshInterval = refreshInterval
            self.leaveDelayMs = leaveDelayMs
            self.restartInterval = restartInterval
        }

        /// The defaults, with the leave delay capped by the server's
        /// `m.delayed_events.max_delay_ms` and restarts kept inside it.
        public static func capped(maxDelayMs: Int?) -> Timing {
            var timing = Timing()
            if let maxDelayMs, maxDelayMs > 0, maxDelayMs < timing.leaveDelayMs {
                timing.leaveDelayMs = maxDelayMs
                timing.restartInterval = .milliseconds(max(1, maxDelayMs * 2 / 5))
            }
            return timing
        }
    }

    /// Hands the delayed leave to the homeserver (MSC4195 delegated
    /// delayed leaves), which restarts it while our participant is
    /// connected to its SFU. Only for local SFUs.
    public struct Delegation: Sendable {
        /// Delay of the delegated leave; MSC4195 asks for at least an
        /// hour so the server need not restart it often.
        public var delayMs: Int
        /// Delegate the scheduled leave (`delay_id`) for `memberId`.
        public var delegate: @Sendable (_ memberId: String, _ delayId: String) async throws -> Void

        public init(
            delayMs: Int = 3_600_000,
            delegate: @escaping @Sendable (_ memberId: String, _ delayId: String) async throws -> Void
        ) {
            self.delayMs = delayMs
            self.delegate = delegate
        }

        /// The default delay, capped by `m.delayed_events.max_delay_ms`.
        public static func cappedDelay(maxDelayMs: Int?) -> Int {
            guard let maxDelayMs, maxDelayMs > 0 else { return 3_600_000 }
            return min(3_600_000, maxDelayMs)
        }
    }

    public enum State: Hashable, Sendable {
        case idle
        case joined
        case ended
    }

    public typealias Sleeper = @Sendable (Duration) async throws -> Void
    public typealias Clock = @Sendable () -> Date

    private let transport: any RTCMembershipTransport
    private let roomId: RoomId
    private let encrypted: Bool
    private let timing: Timing
    private let delegation: Delegation?
    private let sleep: Sleeper
    private let now: Clock
    public private(set) var member: RTCMember
    public private(set) var state: State = .idle
    public private(set) var leaveDelayId: String?
    /// Whether the homeserver accepted the delayed leave for delegation.
    public private(set) var isDelegated = false
    private var lastSend: ContinuousClock.Instant?
    /// Last time the server confirmed the delayed leave was pushed back.
    private var lastRestart: Date?
    /// Last time a membership event was accepted.
    private var lastMemberSend: Date?
    private var restartTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var continuations: [AsyncStream<RTCMembershipEvent>.Continuation] = []

    /// - Parameters:
    ///   - encrypted: whether the room is encrypted; member events are
    ///     then Megolm-encrypted, as MSC4143 requires.
    ///   - delegation: when publishing on a local LiveKit SFU, hand the
    ///     delayed leave to the homeserver; on failure the client keeps
    ///     restarting a short delayed leave itself.
    public init(
        transport: any RTCMembershipTransport, roomId: RoomId, slotId: String,
        application: RTCApplication, transports: RTCTransports?, encrypted: Bool,
        timing: Timing = Timing(), delegation: Delegation? = nil,
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
        now: @escaping Clock = { Date() }
    ) {
        self.transport = transport
        self.roomId = roomId
        self.encrypted = encrypted
        self.timing = timing
        self.delegation = delegation
        self.sleep = sleep
        self.now = now
        self.member = .join(slotId: slotId, application: application, transports: transports)
    }

    /// Lifecycle events from now on.
    public func events() -> AsyncStream<RTCMembershipEvent> {
        let (stream, continuation) = AsyncStream<RTCMembershipEvent>.makeStream()
        continuations.append(continuation)
        return stream
    }

    // MARK: - Join, update, leave

    /// Schedule the delayed leave, then send the join, then keep both
    /// alive. If the join fails, the delayed leave is cancelled. With a
    /// delegation, the leave is scheduled with the long delegated delay
    /// and handed to the homeserver after the join; if the homeserver
    /// declines, a short client-restarted leave replaces it.
    public func join() async throws {
        guard state == .idle else { return }
        leaveDelayId = try await scheduleDelayedLeave(
            delayMs: delegation?.delayMs ?? timing.leaveDelayMs)
        lastRestart = now()
        // The delayed leave exists before the join, so a crash in between
        // still ends the membership. Sending the join and handing the
        // leave to the homeserver are independent, so they run together.
        async let delegated: Void = delegateIfNeeded()
        do {
            try await sendMember(member, purpose: "join")
        } catch {
            await delegated
            if let leaveDelayId {
                try? await transport.performDelayedAction(.cancel, delayId: leaveDelayId)
            }
            leaveDelayId = nil
            state = .ended
            throw error
        }
        await delegated
        state = .joined
        MatrixRTCLog.membership.info(
            "Joined delayedLeave=\(self.isDelegated ? "delegated to the homeserver" : "restarted by this client", privacy: .public) member=\(self.member.memberId, privacy: .private(mask: .hash))")
        emit(.joined(memberId: member.memberId))
        startKeepAlive()
    }

    private func scheduleDelayedLeave(delayMs: Int) async throws -> String {
        let delayedLeave = member.leaving(
            reason: RTCLeaveReason(code: RTCLeaveReason.Code.delayedLeave))
        return try await transport.scheduleMemberEvent(
            roomId: roomId, content: delayedLeave.content, encrypted: encrypted,
            delayMs: delayMs, stickyDurationMs: timing.stickyDurationMs)
    }

    private func delegateIfNeeded() async {
        guard let delegation, let delayId = leaveDelayId else { return }
        await delegateOrFallBack(delegation, delayId: delayId)
    }

    /// Delegate the long delayed leave, or replace it with a short one
    /// the client restarts. If even that cannot be scheduled, the long
    /// leave stays as a last resort.
    private func delegateOrFallBack(_ delegation: Delegation, delayId: String) async {
        do {
            try await delegation.delegate(member.memberId, delayId)
            isDelegated = true
            return
        } catch {
            MatrixRTCLog.membership.error(
                "Delayed leave delegation declined, falling back to client restarts: \(error.localizedDescription, privacy: .public)")
        }
        guard let shortId = try? await scheduleDelayedLeave(delayMs: timing.leaveDelayMs) else {
            return
        }
        try? await transport.performDelayedAction(.cancel, delayId: delayId)
        leaveDelayId = shortId
        lastRestart = now()
    }

    /// Re-send the membership with new application settings (e.g. a
    /// changed call intent) or transports. Keeps the member ID.
    public func update(application: RTCApplication? = nil, transports: RTCTransports? = nil)
        async throws
    {
        guard state == .joined else { return }
        if let application { member.application = application }
        if let transports { member.transports = transports }
        try await sendMember(member, purpose: "update")
        restartRefreshTimer()
    }

    /// Leave with `reason`: send the explicit leave, then cancel the
    /// delayed one. If the explicit leave cannot be sent, the delayed
    /// leave is sent immediately instead so peers still see the leave.
    public func leave(reason: RTCLeaveReason = RTCLeaveReason(code: RTCLeaveReason.Code.leave))
        async throws
    {
        guard state == .joined else { return }
        stopKeepAlive()
        state = .ended
        let leaving = member.leaving(reason: reason)
        defer { finish(.left(memberId: member.memberId, code: reason.code)) }
        do {
            try await sendMember(leaving, purpose: "leave (\(reason.code))")
        } catch {
            if let leaveDelayId {
                try? await transport.performDelayedAction(.send, delayId: leaveDelayId)
            }
            leaveDelayId = nil
            throw error
        }
        if let leaveDelayId {
            try? await transport.performDelayedAction(.cancel, delayId: leaveDelayId)
        }
        leaveDelayId = nil
    }

    /// React to the slot's latest resolved state. Leaves when the slot is
    /// no longer joinable (closed, or the room's encryption no longer
    /// matches the slot), or when room encryption changed under this
    /// membership. MSC4143 says clients should send an explicit leave so
    /// a lingering join isn't revived when the slot reopens.
    public func slotDidChange(_ session: RTCSessionState, roomIsEncrypted: Bool) async {
        guard state == .joined else { return }
        if roomIsEncrypted != encrypted {
            try? await leave(reason: RTCLeaveReason(
                code: RTCLeaveReason.Code.slotClosed, reason: "Room encryption changed"))
        } else if !session.isJoinable {
            try? await leave(reason: RTCLeaveReason(code: RTCLeaveReason.Code.slotClosed))
        }
    }

    /// Treat the membership as gone without sending anything, e.g. when
    /// the homeserver fired a delegated delayed leave this client never
    /// saw. Emits `.lost`; a fresh membership is needed to return.
    public func markLost(reason: String) {
        lose(reason: reason)
    }

    // MARK: - Keep-alive

    /// Restart the delayed leave once. Not-found, or a conflict (MSC4140's
    /// HTTP 409: already sent or cancelled), means the membership is gone
    /// now. Other failures are retried at the next restart, but once no
    /// restart has succeeded for longer than the leave delay, the server
    /// has sent the leave regardless.
    func restartDelayedLeave() async {
        guard state == .joined, let leaveDelayId else { return }
        do {
            try await transport.performDelayedAction(.restart, delayId: leaveDelayId)
            lastRestart = now()
        } catch MatrixError.serverError(code: "M_NOT_FOUND", _, _) {
            lose(reason: "Delayed leave no longer scheduled")
        } catch MatrixError.conflict {
            lose(reason: "Delayed leave already sent or cancelled")
        } catch {
            MatrixRTCLog.membership.error(
                "Delayed leave restart failed, will retry: \(error.localizedDescription, privacy: .public)")
            let delay = TimeInterval(timing.leaveDelayMs) / 1000
            if let lastRestart, now().timeIntervalSince(lastRestart) >= delay {
                lose(reason: "Delayed leave not restarted within its delay")
            }
        }
    }

    /// Re-send the membership before its stickiness ends. Failures are
    /// retried at the next refresh; once the last accepted membership
    /// would no longer be sticky, peers consider us gone.
    func refreshMembership() async {
        guard state == .joined else { return }
        do {
            try await sendMember(member, purpose: "refresh")
        } catch {
            let sticky = TimeInterval(timing.stickyDurationMs) / 1000
            if let lastMemberSend, now().timeIntervalSince(lastMemberSend) >= sticky {
                lose(reason: "Membership expired before it could be refreshed")
            }
        }
    }

    private func startKeepAlive() {
        // A delegated leave is restarted by the homeserver.
        if leaveDelayId != nil, !isDelegated {
            let interval = timing.restartInterval
            let sleep = self.sleep
            restartTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await sleep(interval) } catch { return }
                    await self?.restartDelayedLeave()
                }
            }
        }
        restartRefreshTimer()
    }

    private func restartRefreshTimer() {
        refreshTask?.cancel()
        let interval = timing.refreshInterval
        let sleep = self.sleep
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await sleep(interval) } catch { return }
                await self?.refreshMembership()
            }
        }
    }

    private func stopKeepAlive() {
        restartTask?.cancel()
        refreshTask?.cancel()
        restartTask = nil
        refreshTask = nil
    }

    private func lose(reason: String) {
        guard state == .joined else { return }
        MatrixRTCLog.membership.error(
            "Membership lost: \(reason, privacy: .public) member=\(self.member.memberId, privacy: .private(mask: .hash))")
        stopKeepAlive()
        state = .ended
        leaveDelayId = nil
        finish(.lost(memberId: member.memberId, reason: reason))
    }

    // MARK: - Sending

    /// Send a member event, at least 1 ms after the previous one: MSC4354
    /// tie-breaks same-millisecond events by event ID, which could let an
    /// older event win.
    private func sendMember(_ member: RTCMember, purpose: String) async throws {
        if let lastSend, ContinuousClock.now - lastSend < .milliseconds(2) {
            try await Task.sleep(for: .milliseconds(2))
        }
        do {
            try await transport.sendMemberEvent(
                roomId: roomId, content: member.content, encrypted: encrypted,
                stickyDurationMs: timing.stickyDurationMs)
        } catch {
            MatrixRTCLog.membership.error(
                "Membership send failed purpose=\(purpose, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw error
        }
        MatrixRTCLog.membership.info(
            "Membership sent purpose=\(purpose, privacy: .public) member=\(member.memberId, privacy: .private(mask: .hash))")
        lastSend = .now
        lastMemberSend = now()
    }

    private func emit(_ event: RTCMembershipEvent) {
        for continuation in continuations { continuation.yield(event) }
    }

    private func finish(_ event: RTCMembershipEvent) {
        emit(event)
        for continuation in continuations { continuation.finish() }
        continuations.removeAll()
    }
}
