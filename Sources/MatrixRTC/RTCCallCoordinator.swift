import Foundation
import MatrixKit

/// Room data a call needs, read from wherever the app keeps it (the
/// normalized store in Relay). MatrixRTC does not depend on the store.
public protocol RTCSessionSource: Sendable {
    /// `m.rtc.slot` content by slot ID (see `RTCSlotLoader`).
    func slotContents(roomId: RoomId, slotId: String) async throws -> [String: [String: AnyCodable]]
    /// The room's resolved `m.rtc.member` ephemeral map.
    func memberEntries(roomId: RoomId, now: Date) async throws -> [StickyMapEntry]
    /// A user's room membership, or nil when unknown locally.
    func membership(of user: UserId, in roomId: RoomId) async -> Membership?
    /// Whether the room is encrypted.
    func isEncrypted(roomId: RoomId) async -> Bool
    /// Fetch the room's members so unknown memberships resolve.
    func refreshMembers(roomId: RoomId) async
}

/// The LiveKit endpoints a call uses (MSC4195). `LiveKitService` conforms.
public protocol RTCLiveKitEndpoints: Sendable {
    func localTransports() async throws -> [LiveKitTransport]
    func token(for sfu: LiveKitSFU, roomId: RoomId, slotId: String, memberId: String) async throws -> String
    func delegateDelayedLeave(
        sfuURL: URL, roomId: RoomId, slotId: String, memberId: String, delayId: String
    ) async throws
}

extension LiveKitService: RTCLiveKitEndpoints {}

/// One SFU connection: where to connect and the token for it.
public struct RTCConnection: Hashable, Sendable {
    public var sfu: LiveKitSFU
    public var token: String
    /// Whether we publish our media on this SFU (otherwise subscribe only).
    public var isPublishing: Bool

    public init(sfu: LiveKitSFU, token: String, isPublishing: Bool) {
        self.sfu = sfu
        self.token = token
        self.isPublishing = isPublishing
    }
}

/// What the app needs to render a call at one moment.
public struct RTCCallSnapshot: Hashable, Sendable {
    /// Our member ID in the slot.
    public var ownMemberId: String
    /// Members joined to the slot, including us.
    public var members: [RTCJoinedMember]
    /// SFUs to connect to, our publishing SFU first. SFUs whose token
    /// could not be fetched are absent until a later refresh succeeds.
    public var connections: [RTCConnection]

    public init(ownMemberId: String, members: [RTCJoinedMember], connections: [RTCConnection]) {
        self.ownMemberId = ownMemberId
        self.members = members
        self.connections = connections
    }

    /// The member behind a LiveKit participant identity, if any.
    /// Participants without one should be flagged to the user
    /// (MSC4143 "Unmappable RTC streams").
    public func member(forParticipantIdentity identity: String) -> RTCJoinedMember? {
        members.first {
            LiveKitTransportRules.participantIdentity(
                sender: $0.sender, memberId: $0.member.memberId) == identity
        }
    }
}

/// Call lifecycle events for the app.
public enum RTCCallEvent: Hashable, Sendable {
    /// Members or connections changed.
    case updated(RTCCallSnapshot)
    /// Key material for the transport's key provider.
    case key(RTCKeyEvent)
    /// The call ended for us: we left, were forced out (slot closed,
    /// encryption changed), or lost the membership. Join again to return.
    case ended(RTCMembershipEvent)
}

/// Errors starting a call.
public enum RTCCallError: Error, Hashable, Sendable {
    /// No LiveKit SFU is available: our homeserver offers none and no
    /// member publishes on one.
    case noSFUAvailable
    /// The slot is not open for joining in this room.
    case slotNotJoinable
}

/// One device's participation in one MatrixRTC `m.call` slot: joins the
/// slot, keeps the membership alive, tracks who else is joined, picks
/// and authorizes the LiveKit SFUs to connect to, and runs `m.per_member`
/// encryption in encrypted rooms (MSC4143, MSC4195, MSC4196).
///
/// Call `refresh()` whenever the room's state or memberships may have
/// changed (e.g. after each sync); the coordinator also refreshes itself
/// when the earliest membership expires. Media is the app's job: connect
/// to `RTCCallSnapshot.connections` and install keys from `.key` events.
public actor RTCCallCoordinator {
    public struct Configuration: Sendable {
        public var roomId: RoomId
        public var ownUserId: UserId
        public var application: CallApplication
        /// Membership timing; cap with the server's `max_delay_ms`.
        public var membershipTiming: RTCSlotMembership.Timing
        /// Delegated leave delay; cap with the server's `max_delay_ms`.
        public var delegatedLeaveDelayMs: Int

        public init(
            roomId: RoomId, ownUserId: UserId, application: CallApplication,
            membershipTiming: RTCSlotMembership.Timing = .init(),
            delegatedLeaveDelayMs: Int = 3_600_000
        ) {
            self.roomId = roomId
            self.ownUserId = ownUserId
            self.application = application
            self.membershipTiming = membershipTiming
            self.delegatedLeaveDelayMs = delegatedLeaveDelayMs
        }
    }

    public typealias Sleeper = @Sendable (Duration) async throws -> Void
    public typealias Clock = @Sendable () -> Date

    private let configuration: Configuration
    private let source: any RTCSessionSource
    private let endpoints: any RTCLiveKitEndpoints
    private let membershipTransport: any RTCMembershipTransport
    private let keyTransport: any RTCKeyTransport
    private let toDevice: @Sendable () async -> AsyncStream<[BasicEvent]>
    private let sleep: Sleeper
    private let now: Clock
    private let slotId = CallApplication.slotId

    private var membership: RTCSlotMembership?
    private var encryption: RTCPerMemberEncryption?
    private var publish: LiveKitTransport?
    private var tokens: [URL: RTCConnection] = [:]
    private var snapshot: RTCCallSnapshot?
    private var encrypted = false
    private var tasks: [Task<Void, Never>] = []
    private var expiryTask: Task<Void, Never>?
    private var continuations: [AsyncStream<RTCCallEvent>.Continuation] = []
    private var ended = false
    /// Whether our membership has appeared in a resolved session yet, and
    /// whether its later disappearance was reported.
    private var ownMembershipSeen = false
    private var ownMembershipMissingReported = false

    public init(
        configuration: Configuration, source: any RTCSessionSource,
        endpoints: any RTCLiveKitEndpoints, membershipTransport: any RTCMembershipTransport,
        keyTransport: any RTCKeyTransport,
        toDevice: @escaping @Sendable () async -> AsyncStream<[BasicEvent]>,
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
        now: @escaping Clock = { Date() }
    ) {
        self.configuration = configuration
        self.source = source
        self.endpoints = endpoints
        self.membershipTransport = membershipTransport
        self.keyTransport = keyTransport
        self.toDevice = toDevice
        self.sleep = sleep
        self.now = now
    }

    /// A coordinator backed by `client` for signaling, keys, and LiveKit.
    public init(client: MatrixClient, configuration: Configuration, source: any RTCSessionSource) {
        self.init(
            configuration: configuration, source: source,
            endpoints: LiveKitService(client: client), membershipTransport: client,
            keyTransport: client, toDevice: { await client.decryptedToDevice() })
    }

    /// Events from now on.
    public func events() -> AsyncStream<RTCCallEvent> {
        let (stream, continuation) = AsyncStream<RTCCallEvent>.makeStream()
        continuations.append(continuation)
        if let snapshot { continuation.yield(.updated(snapshot)) }
        return stream
    }

    // MARK: - Join and leave

    /// Join the slot and authorize the SFUs to connect to. Throws when the
    /// slot is not joinable, no SFU is reachable, or our publishing SFU's
    /// token cannot be fetched (the membership is then left again).
    @discardableResult
    public func join() async throws -> RTCCallSnapshot {
        let roomId = configuration.roomId
        encrypted = await source.isEncrypted(roomId: roomId)
        let session = try await resolve()
        guard session.isJoinable else { throw RTCCallError.slotNotJoinable }
        let local = (try? await endpoints.localTransports()) ?? []
        guard let publish = LiveKitTransportRules.publishTransport(local: local, members: session.members)
        else { throw RTCCallError.noSFUAvailable }
        self.publish = publish

        let endpoints = self.endpoints
        let delegation = publish.serverName == nil
            ? RTCSlotMembership.Delegation(delayMs: configuration.delegatedLeaveDelayMs) {
                memberId, delayId in
                try await endpoints.delegateDelayedLeave(
                    sfuURL: publish.url, roomId: roomId, slotId: CallApplication.slotId,
                    memberId: memberId, delayId: delayId)
            }
            : nil
        let membership = RTCSlotMembership(
            transport: membershipTransport, roomId: roomId, slotId: slotId,
            application: configuration.application.application,
            transports: RTCTransports(published: [publish.transport], canSubscribe: [LiveKitTransport.type]),
            encrypted: encrypted, timing: configuration.membershipTiming, delegation: delegation,
            sleep: sleep, now: now)
        self.membership = membership
        let membershipEvents = await membership.events()
        tasks.append(Task { [weak self] in
            for await event in membershipEvents {
                if case .joined = event { continue }
                await self?.finish(event)
            }
        })
        try await membership.join()
        let ownMemberId = await membership.member.memberId

        if encrypted {
            let encryption = RTCPerMemberEncryption(
                transport: keyTransport, roomId: roomId, ownSender: configuration.ownUserId,
                ownMemberId: ownMemberId, sleep: sleep, now: now)
            self.encryption = encryption
            let keyEvents = await encryption.events()
            tasks.append(Task { [weak self] in
                for await event in keyEvents { await self?.emit(.key(event)) }
            })
            let toDevice = self.toDevice
            tasks.append(Task {
                for await batch in await toDevice() {
                    for event in batch { await encryption.ingest(event) }
                }
            })
            await encryption.start(members: session.members)
        }

        do {
            try await authorize(members: session.members, ownMemberId: ownMemberId, required: true)
        } catch {
            try? await membership.leave(reason: RTCLeaveReason(code: CallApplication.LeaveCode.transportError))
            throw error
        }
        publishSnapshot(members: session.members, ownMemberId: ownMemberId)
        scheduleExpiryRefresh(session.nextExpiry)
        if !session.unknownMembershipSenders.isEmpty {
            await source.refreshMembers(roomId: roomId)
        }
        return snapshot ?? RTCCallSnapshot(ownMemberId: ownMemberId, members: [], connections: [])
    }

    /// Leave the slot with `reason` and stop all work.
    public func leave(reason: RTCLeaveReason = RTCLeaveReason(code: RTCLeaveReason.Code.leave)) async {
        try? await membership?.leave(reason: reason)
        // The membership's `.left` event finishes the call; make sure even
        // if the leave failed before emitting it.
        if !ended, let memberId = await membership?.member.memberId {
            await finish(.left(memberId: memberId, code: reason.code))
        }
    }

    /// Re-send the membership with new `m.call` settings (e.g. intent).
    public func update(application: CallApplication) async throws {
        try await membership?.update(application: application.application)
    }

    // MARK: - Refresh

    /// Re-resolve the session from the source: leave if the slot closed or
    /// the room's encryption changed, rotate keys for membership changes,
    /// and authorize newly needed SFUs.
    public func refresh() async {
        guard !ended, let membership, let ownMemberId = snapshot?.ownMemberId else { return }
        guard let session = try? await resolve() else { return }
        let roomIsEncrypted = await source.isEncrypted(roomId: configuration.roomId)
        await membership.slotDidChange(session, roomIsEncrypted: roomIsEncrypted)
        guard await membership.state == .joined else { return }
        // A delegated delayed leave fires without this client noticing:
        // peers drop us while we still consider ourselves joined.
        if session.members.contains(where: { $0.member.memberId == ownMemberId }) {
            ownMembershipSeen = true
        } else if ownMembershipSeen, !ownMembershipMissingReported, session.isJoinable {
            ownMembershipMissingReported = true
            MatrixRTCLog.membership.error(
                "Own membership no longer in the session (its delayed leave probably fired) member=\(ownMemberId, privacy: .private(mask: .hash))")
        }
        await encryption?.membersChanged(session.members)
        try? await authorize(members: session.members, ownMemberId: ownMemberId, required: false)
        publishSnapshot(members: session.members, ownMemberId: ownMemberId)
        scheduleExpiryRefresh(session.nextExpiry)
        if !session.unknownMembershipSenders.isEmpty {
            await source.refreshMembers(roomId: configuration.roomId)
        }
    }

    private func resolve() async throws -> RTCSessionState {
        let roomId = configuration.roomId
        let slots = try await source.slotContents(roomId: roomId, slotId: slotId)
        let entries = try await source.memberEntries(roomId: roomId, now: now())
        var memberships: [UserId: Membership?] = [:]
        for sender in Set(entries.map(\.key.sender)) {
            memberships[sender] = await source.membership(of: sender, in: roomId)
        }
        return RTCSessionResolver.resolve(
            slotId: slotId, slotContents: slots, memberEntries: entries,
            membership: { memberships[$0] ?? nil },
            roomIsEncrypted: await source.isEncrypted(roomId: roomId), now: now())
    }

    /// Fetch tokens for SFUs we are not yet authorized on and drop SFUs
    /// no one publishes on any more. Our publishing SFU is always kept.
    private func authorize(members: [RTCJoinedMember], ownMemberId: String, required: Bool) async throws {
        let others = members.filter { $0.member.memberId != ownMemberId }
        let targets = LiveKitTransportRules.connectionTargets(
            publishing: publish, members: others, ownServerName: configuration.ownUserId.serverName)
        let wanted = Set(targets.map(\.url))
        tokens = tokens.filter { wanted.contains($0.key) }
        for (index, sfu) in targets.enumerated() where tokens[sfu.url] == nil {
            do {
                let token = try await endpoints.token(
                    for: sfu, roomId: configuration.roomId, slotId: slotId, memberId: ownMemberId)
                tokens[sfu.url] = RTCConnection(sfu: sfu, token: token, isPublishing: index == 0)
            } catch {
                // Our own SFU is required to join; others retry on refresh.
                if required, index == 0 { throw error }
            }
        }
    }

    private func publishSnapshot(members: [RTCJoinedMember], ownMemberId: String) {
        let ordered = tokens.values.sorted { lhs, rhs in
            lhs.isPublishing != rhs.isPublishing
                ? lhs.isPublishing : lhs.sfu.url.absoluteString < rhs.sfu.url.absoluteString
        }
        let next = RTCCallSnapshot(ownMemberId: ownMemberId, members: members, connections: ordered)
        guard next != snapshot else { return }
        snapshot = next
        emit(.updated(next))
    }

    /// Stickiness ends without sync activity, so refresh when the first
    /// membership is due to expire.
    private func scheduleExpiryRefresh(_ expiry: Date?) {
        expiryTask?.cancel()
        guard let expiry else { return }
        let delay = max(0, expiry.timeIntervalSince(now())) + 1
        let sleep = self.sleep
        expiryTask = Task { [weak self] in
            do { try await sleep(.milliseconds(Int(delay * 1000))) } catch { return }
            await self?.refresh()
        }
    }

    // MARK: - Events

    private func emit(_ event: RTCCallEvent) {
        for continuation in continuations { continuation.yield(event) }
    }

    private func finish(_ event: RTCMembershipEvent) async {
        guard !ended else { return }
        ended = true
        expiryTask?.cancel()
        for task in tasks { task.cancel() }
        tasks.removeAll()
        await encryption?.stop()
        emit(.ended(event))
        for continuation in continuations { continuation.finish() }
        continuations.removeAll()
    }
}
