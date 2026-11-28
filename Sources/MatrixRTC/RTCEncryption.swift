import Foundation
import MatrixKit

/// The content of an `m.rtc.encryption_key` to-device event (MSC4143
/// `m.per_member`): one member's media key at one rolling index.
public struct RTCEncryptionKey: Hashable, Sendable {
    /// Minimum key length: MSC4195 requires at least 32 bytes for
    /// `m.livekit`, the only transport.
    public static let minimumKeyLength = 32

    public var roomId: RoomId
    /// The sender's `member.id` in the slot.
    public var memberId: String
    /// Rolling index, 0–255, wrapping (usable as an SFrame key ID).
    public var index: Int
    /// Raw key bytes.
    public var key: Data

    public init(roomId: RoomId, memberId: String, index: Int, key: Data) {
        self.roomId = roomId
        self.memberId = memberId
        self.index = index
        self.key = key
    }

    /// Nil unless every field is present and valid: an index in 0–255
    /// and an unpadded-base64 key of at least `minimumKeyLength` bytes.
    public init?(content: [String: AnyCodable]) {
        guard
            let roomId = content["room_id"]?.stringValue,
            let memberId = content["member_id"]?.stringValue, !memberId.isEmpty,
            let mediaKey = content["media_key"]?.objectValue,
            case .int(let index)? = mediaKey["index"], (0...255).contains(index),
            let encoded = mediaKey["key"]?.stringValue,
            let key = Self.decodeUnpadded(encoded), key.count >= Self.minimumKeyLength
        else { return nil }
        self.init(roomId: RoomId(unchecked: roomId), memberId: memberId, index: index, key: key)
    }

    public var content: [String: AnyCodable] {
        [
            "room_id": .string(roomId.value),
            "member_id": .string(memberId),
            "media_key": .object([
                "index": .int(index),
                "key": .string(key.base64EncodedString()
                    .trimmingCharacters(in: CharacterSet(charactersIn: "="))),
            ]),
        ]
    }

    private static func decodeUnpadded(_ text: String) -> Data? {
        guard !text.contains("=") else { return nil }
        let padding = (4 - text.count % 4) % 4
        return Data(base64Encoded: text + String(repeating: "=", count: padding))
    }
}

/// A media key ready for the transport's key provider.
public struct RTCMediaKey: Hashable, Sendable {
    public var sender: UserId
    public var memberId: String
    /// The LiveKit participant identity the key belongs to (MSC4195).
    public var identity: String
    public var index: Int
    public var key: Data

    public init(sender: UserId, memberId: String, index: Int, key: Data) {
        self.sender = sender
        self.memberId = memberId
        self.identity = LiveKitTransportRules.participantIdentity(sender: sender, memberId: memberId)
        self.index = index
        self.key = key
    }
}

/// Key material for the transport's key provider.
public enum RTCKeyEvent: Hashable, Sendable {
    /// Start encrypting our media with this key (install it as our own).
    case ownKeyActivated(RTCMediaKey)
    /// A validated key for another member's media.
    case remoteKey(RTCMediaKey)
}

/// How keys reach other devices, and who those devices are.
/// `MatrixClient` conforms; tests substitute a recorder.
public protocol RTCKeyTransport: Sendable {
    /// The device that encrypted `member`'s membership event, with its
    /// cross-signing status; nil when it cannot be determined.
    func device(of member: RTCJoinedMember, in roomId: RoomId) async -> SenderDevice?
    /// Olm-encrypt `content` as `m.rtc.encryption_key` to one device.
    func sendKey(content: [String: AnyCodable], to user: UserId, device: DeviceId) async throws
}

extension MatrixClient: RTCKeyTransport {
    public func device(of member: RTCJoinedMember, in roomId: RoomId) async -> SenderDevice? {
        guard let info = member.encryptionInfo else { return nil }
        return try? await senderDevice(sender: member.sender, encryptionInfo: info, in: roomId)
    }

    public func sendKey(
        content: [String: AnyCodable], to user: UserId, device: DeviceId
    ) async throws {
        try await olm.sendEncrypted(
            eventType: RTCIdentifier.encryptionKeyEventType, content: content,
            to: user, devices: [device])
    }
}

/// `m.per_member` key management for one membership (MSC4143, with the
/// MSC4195 key length).
///
/// Outbound: a fresh 32-byte key from the system CSPRNG, shared over
/// Olm only with the devices that encrypted joined members' events.
/// Rotation follows MSC4143's guidance:
/// - every leave rotates (no grace), so leavers cannot decrypt later media;
/// - a join rotates unless the newest key is younger than `joinGrace`,
///   in which case the joiner just receives that key;
/// - a new key is used only after `activationDelay`, covering to-device
///   latency; leaves during that window are coalesced into one further
///   rotation when it ends;
/// - keys also rotate every `periodicRotation`.
/// Failed deliveries are retried with backoff without holding back
/// anyone else.
///
/// Inbound: keys must arrive Olm-encrypted, from the member's own user
/// and the device that encrypted their membership event, which must be
/// cross-signed (MSC4153). Keys whose membership is not known yet are
/// held briefly and applied when it appears.
///
/// Keys live in memory only and are never logged.
public actor RTCPerMemberEncryption {
    public struct Timing: Sendable {
        public var activationDelay: Duration
        public var joinGrace: TimeInterval
        public var periodicRotation: Duration
        /// How long keys for unknown members are held.
        public var pendingLifetime: TimeInterval
        /// Held-key bounds: other devices fill this buffer, so it is
        /// capped (newest kept per member; new members dropped when full).
        public var maxHeldMembers = 64
        public var maxHeldKeysPerMember = 16
        public var keyLength: Int

        public init(
            activationDelay: Duration = .seconds(5), joinGrace: TimeInterval = 10,
            periodicRotation: Duration = .seconds(3600), pendingLifetime: TimeInterval = 300,
            keyLength: Int = 32
        ) {
            self.activationDelay = activationDelay
            self.joinGrace = joinGrace
            self.periodicRotation = periodicRotation
            self.pendingLifetime = pendingLifetime
            self.keyLength = keyLength
        }
    }

    public typealias Sleeper = @Sendable (Duration) async throws -> Void
    public typealias Clock = @Sendable () -> Date

    private struct OwnKey {
        var index: Int
        var key: Data
        var createdAt: Date
    }

    private let transport: any RTCKeyTransport
    private let roomId: RoomId
    private let ownSender: UserId
    private let ownMemberId: String
    private let requireCrossSigned: Bool
    private let timing: Timing
    private let sleep: Sleeper
    private let now: Clock

    private var current: OwnKey?
    private var pending: OwnKey?
    private var rotateWhenPendingActivates = false
    private var members: [String: RTCJoinedMember] = [:]
    private var devices: [String: SenderDevice] = [:]
    /// Members still owed our newest key after a failed delivery.
    private var undelivered: Set<String> = []
    private var heldKeys: [String: [(event: BasicEvent, at: Date)]] = [:]
    private var activationTask: Task<Void, Never>?
    private var periodicTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var continuations: [AsyncStream<RTCKeyEvent>.Continuation] = []
    private var stopped = false

    public init(
        transport: any RTCKeyTransport, roomId: RoomId, ownSender: UserId, ownMemberId: String,
        requireCrossSigned: Bool = true, timing: Timing = Timing(),
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) },
        now: @escaping Clock = { Date() }
    ) {
        self.transport = transport
        self.roomId = roomId
        self.ownSender = ownSender
        self.ownMemberId = ownMemberId
        self.requireCrossSigned = requireCrossSigned
        self.timing = timing
        self.sleep = sleep
        self.now = now
    }

    /// Key events from now on.
    public func events() -> AsyncStream<RTCKeyEvent> {
        let (stream, continuation) = AsyncStream<RTCKeyEvent>.makeStream()
        continuations.append(continuation)
        return stream
    }

    /// The index of the key our media is encrypted with.
    public var activeIndex: Int? { current?.index }
    /// The index of a generated key not yet in use.
    public var pendingIndex: Int? { pending?.index }

    // MARK: - Lifecycle

    /// Seed the device cache with lookups done ahead of `start`, keyed by
    /// member ID, so the first key send doesn't wait on them.
    public func prime(devices known: [String: SenderDevice]) {
        devices.merge(known) { current, _ in current }
    }

    /// Create and activate our first key (no peer holds an older one to
    /// wait for), share it with `members`, and start periodic rotation.
    public func start(members initial: [RTCJoinedMember]) async {
        guard current == nil, !stopped else { return }
        let first = OwnKey(index: 0, key: generateKey(), createdAt: now())
        current = first
        emit(.ownKeyActivated(ownMediaKey(first)))
        members = others(initial)
        MatrixRTCLog.encryption.info(
            "Started key distribution members=\(self.members.count, privacy: .public) room=\(self.roomId.value, privacy: .private(mask: .hash))")
        await send(first, to: Set(members.keys))
        let interval = timing.periodicRotation
        let sleep = self.sleep
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await sleep(interval) } catch { return }
                await self?.periodicRotate()
            }
        }
    }

    /// Forget every key and stop all timers.
    public func stop() {
        stopped = true
        activationTask?.cancel()
        periodicTask?.cancel()
        retryTask?.cancel()
        current = nil
        pending = nil
        members.removeAll()
        devices.removeAll()
        heldKeys.removeAll()
        undelivered.removeAll()
        for continuation in continuations { continuation.finish() }
        continuations.removeAll()
    }

    // MARK: - Membership changes

    /// Apply the slot's latest joined members (ours is ignored).
    public func membersChanged(_ latest: [RTCJoinedMember]) async {
        guard current != nil, !stopped else { return }
        let next = others(latest)
        let left = Set(members.keys).subtracting(next.keys)
        let joined = Set(next.keys).subtracting(members.keys)
        members = next
        if !joined.isEmpty || !left.isEmpty {
            MatrixRTCLog.encryption.info(
                "Members changed joined=\(joined.count, privacy: .public) left=\(left.count, privacy: .public) members=\(next.count, privacy: .public)")
        }
        for id in left {
            devices[id] = nil
            undelivered.remove(id)
        }
        if !left.isEmpty {
            if let pending {
                // Coalesce: the pending key reached a leaver, so another
                // rotation follows as soon as it activates. Joiners still
                // get it so they can decrypt us in the meantime.
                rotateWhenPendingActivates = true
                await send(pending, to: joined)
            } else {
                await rotate()
            }
        } else if !joined.isEmpty, let newest = pending ?? current {
            if now().timeIntervalSince(newest.createdAt) < timing.joinGrace {
                await send(newest, to: joined)
            } else {
                await rotate()
            }
        }
        for id in joined where heldKeys[id] != nil {
            await releaseHeldKeys(for: id)
        }
    }

    // MARK: - Rotation

    private func rotate() async {
        guard let newest = pending ?? current, !stopped else { return }
        let next = OwnKey(index: (newest.index + 1) % 256, key: generateKey(), createdAt: now())
        pending = next
        rotateWhenPendingActivates = false
        await send(next, to: Set(members.keys))
        activationTask?.cancel()
        let delay = timing.activationDelay
        let sleep = self.sleep
        activationTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.activatePendingKey()
        }
    }

    /// Switch our media to the pending key, then rotate again if members
    /// left while it was pending.
    func activatePendingKey() async {
        guard let pending, !stopped else { return }
        current = pending
        self.pending = nil
        emit(.ownKeyActivated(ownMediaKey(pending)))
        if rotateWhenPendingActivates {
            await rotate()
        }
    }

    func periodicRotate() async {
        guard pending == nil else { return }
        await rotate()
    }

    // MARK: - Outbound

    private func send(_ key: OwnKey, to memberIds: Set<String>) async {
        let content = RTCEncryptionKey(
            roomId: roomId, memberId: ownMemberId, index: key.index, key: key.key).content
        var failed: Set<String> = []
        for id in memberIds.sorted() {
            guard let member = members[id] else { continue }
            guard let device = await device(for: member) else {
                MatrixRTCLog.encryption.error(
                    "Key not sent: \(member.encryptionInfo == nil ? "membership has no encryption info" : "sender device unknown", privacy: .public) index=\(key.index, privacy: .public) user=\(member.sender.value, privacy: .private(mask: .hash)) member=\(id, privacy: .private(mask: .hash))")
                continue
            }
            if requireCrossSigned, !device.isCrossSigned {
                MatrixRTCLog.encryption.error(
                    "Key not sent: device not cross-signed index=\(key.index, privacy: .public) user=\(member.sender.value, privacy: .private(mask: .hash)) device=\(device.deviceId.value, privacy: .private(mask: .hash))")
                continue
            }
            do {
                try await transport.sendKey(content: content, to: member.sender, device: device.deviceId)
                undelivered.remove(id)
                MatrixRTCLog.encryption.info(
                    "Key sent index=\(key.index, privacy: .public) user=\(member.sender.value, privacy: .private(mask: .hash)) device=\(device.deviceId.value, privacy: .private(mask: .hash))")
            } catch {
                failed.insert(id)
                MatrixRTCLog.encryption.error(
                    "Key send failed, will retry index=\(key.index, privacy: .public) user=\(member.sender.value, privacy: .private(mask: .hash)): \(error.localizedDescription, privacy: .public)")
            }
        }
        if !failed.isEmpty {
            undelivered.formUnion(failed)
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        let sleep = self.sleep
        retryTask = Task { [weak self] in
            var backoff = Duration.seconds(1)
            while !Task.isCancelled {
                do { try await sleep(backoff) } catch { return }
                guard let self, await self.retryUndelivered() else { return }
                backoff = min(backoff * 2, .seconds(30))
            }
        }
    }

    /// Re-send our newest key to members still owed it. Returns whether
    /// any remain.
    func retryUndelivered() async -> Bool {
        guard let newest = pending ?? current, !stopped else { return false }
        let owed = undelivered
        undelivered.removeAll()
        await send(newest, to: owed)
        if undelivered.isEmpty { retryTask = nil }
        return !undelivered.isEmpty
    }

    private func device(for member: RTCJoinedMember) async -> SenderDevice? {
        if let cached = devices[member.member.memberId] { return cached }
        let device = await transport.device(of: member, in: roomId)
        if let device { devices[member.member.memberId] = device }
        return device
    }

    // MARK: - Inbound

    /// Process a decrypted to-device event. Anything other than a valid,
    /// Olm-encrypted `m.rtc.encryption_key` for this room is ignored.
    public func ingest(_ event: BasicEvent) async {
        guard !stopped, event.type == RTCIdentifier.encryptionKeyEventType else { return }
        guard
            event.olmOrigin != nil,
            event.sender != nil,
            let key = RTCEncryptionKey(content: event.content)
        else {
            MatrixRTCLog.encryption.error(
                "Key rejected: \(event.olmOrigin == nil ? "not Olm-encrypted" : "malformed", privacy: .public) user=\((event.sender?.value ?? "none"), privacy: .private(mask: .hash))")
            return
        }
        guard key.roomId == roomId, key.memberId != ownMemberId else { return }
        pruneHeldKeys()
        guard let member = members[key.memberId] else {
            MatrixRTCLog.encryption.info(
                "Key held until membership is known index=\(key.index, privacy: .public) member=\(key.memberId, privacy: .private(mask: .hash))")
            guard heldKeys[key.memberId] != nil || heldKeys.count < timing.maxHeldMembers
            else { return }
            var held = heldKeys[key.memberId, default: []]
            held.append((event, now()))
            heldKeys[key.memberId] = Array(held.suffix(timing.maxHeldKeysPerMember))
            return
        }
        await accept(event, key: key, from: member)
    }

    private func accept(_ event: BasicEvent, key: RTCEncryptionKey, from member: RTCJoinedMember) async {
        func reject(_ reason: String) {
            MatrixRTCLog.encryption.error(
                "Key rejected: \(reason, privacy: .public) index=\(key.index, privacy: .public) user=\(member.sender.value, privacy: .private(mask: .hash)) member=\(key.memberId, privacy: .private(mask: .hash))")
        }
        guard let sender = event.sender, sender == member.sender, let origin = event.olmOrigin else {
            return reject("sender is not the member's user")
        }
        guard let device = await device(for: member) else {
            return reject(member.encryptionInfo == nil
                ? "membership has no encryption info" : "sender device unknown")
        }
        guard device.curve25519 == origin.curve25519, device.ed25519 == origin.ed25519 else {
            return reject("sent from a different device than the membership")
        }
        guard !requireCrossSigned || device.isCrossSigned else {
            return reject("device not cross-signed")
        }
        MatrixRTCLog.encryption.info(
            "Key accepted index=\(key.index, privacy: .public) user=\(sender.value, privacy: .private(mask: .hash)) member=\(key.memberId, privacy: .private(mask: .hash))")
        emit(.remoteKey(RTCMediaKey(
            sender: sender, memberId: key.memberId, index: key.index, key: key.key)))
    }

    private func releaseHeldKeys(for memberId: String) async {
        guard let member = members[memberId], let held = heldKeys.removeValue(forKey: memberId)
        else { return }
        for (event, _) in held {
            if let key = RTCEncryptionKey(content: event.content) {
                await accept(event, key: key, from: member)
            }
        }
    }

    private func pruneHeldKeys() {
        let cutoff = now().addingTimeInterval(-timing.pendingLifetime)
        for (id, held) in heldKeys {
            let fresh = held.filter { $0.at > cutoff }
            heldKeys[id] = fresh.isEmpty ? nil : fresh
        }
    }

    // MARK: - Helpers

    private func others(_ list: [RTCJoinedMember]) -> [String: RTCJoinedMember] {
        var result: [String: RTCJoinedMember] = [:]
        for member in list where member.member.memberId != ownMemberId {
            result[member.member.memberId] = member
        }
        return result
    }

    private func generateKey() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<timing.keyLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    private func ownMediaKey(_ key: OwnKey) -> RTCMediaKey {
        RTCMediaKey(sender: ownSender, memberId: ownMemberId, index: key.index, key: key.key)
    }

    private func emit(_ event: RTCKeyEvent) {
        for continuation in continuations { continuation.yield(event) }
    }
}
