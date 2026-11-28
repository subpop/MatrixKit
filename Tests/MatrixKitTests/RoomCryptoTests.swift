import Foundation
import Testing

import MatrixKitTesting

@testable import MatrixKit
@testable import MatrixKitCrypto

#if canImport(SwiftData)
import SwiftData
import MatrixKitSwiftData
#endif

private func roomFixture() throws -> (RoomId, UserId, UserId) {
    (
        RoomId(unchecked: "!room:x"),
        UserId(unchecked: "@alice:x"),
        UserId(unchecked: "@bob:x"))
}

private func wirePair() throws -> (
    alice: RoomCrypto, bob: RoomCrypto,
    aliceSharer: FakeSharer, aliceSender: FakeRoomSender
) {
    _ = try roomFixture()
    let aliceSharer = FakeSharer()
    let aliceSender = FakeRoomSender()
    let alice = RoomCrypto(sharer: aliceSharer, sender: aliceSender)
    let bob = RoomCrypto(
        sharer: FakeSharer(), sender: FakeRoomSender())
    return (alice, bob, aliceSharer, aliceSender)
}

/// Minimal `m.room.message` plaintext for Megolm wire fixtures.
private func megolmPayload(_ body: String, _ room: RoomId) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "room_id": room.value,
        "type": "m.room.message",
        "content": ["body": body, "msgtype": "m.text"],
    ])
}

private final class TestDate: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) {
        self.date = date
    }

    var value: Date {
        lock.withLock { date }
    }

    func advance(by interval: TimeInterval) {
        lock.withLock { date.addTimeInterval(interval) }
    }
}

@Suite("RoomCrypto")
struct RoomCryptoTests {
    @Test("send produces m.room.encrypted with Megolm fields")
    func sendShape() async throws {
        let (room, _, _) = try roomFixture()
        let (alice, _, _, sender) = try wirePair()
        let eventId = try await alice.sendEncryptedContent(room, MessageContent.markdown("hello"))
        #expect(eventId.value == "$fake1")
        let sent = await sender.sent
        #expect(sent.count == 1)
        #expect(sent[0].type == "m.room.encrypted")
        #expect(sent[0].content["algorithm"] == .string("m.megolm.v1.aes-sha2"))
        #expect(sent[0].content["sender_key"] == .string("SELFEDKEY"))
        #expect(sent[0].content["session_id"]?.stringValue != nil)
        #expect(sent[0].content["ciphertext"]?.stringValue != nil)
    }

    @Test("share, receive, decrypt round trip")
    func roundTrip() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, bob, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        #expect(shares.count == 1)
        #expect(shares[0].user == bobUser.value)
        #expect(shares[0].devices == ["BOB"])
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: shares[0].content))
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("hello megolm"))
        let sent = await aliceSender.sent
        let wire = MessageEvent(
            type: sent[0].type, eventId: EventId(unchecked: "$e1"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent[0].content)
        let decrypted = await bob.decryptRoomEvent(wire, in: room)
        #expect(decrypted?.type == "m.room.message")
        #expect(decrypted?.content["body"] == .string("hello megolm"))
        #expect(decrypted?.sender == aliceUser)
    }

    @Test("decryption keeps the top-level sticky object (MSC4354)")
    func decryptKeepsSticky() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, bob, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: shares[0].content))
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("sticky"))
        let sent = await aliceSender.sent
        let wire = MessageEvent(
            type: sent[0].type, eventId: EventId(unchecked: "$e1"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent[0].content,
            unsigned: ["msc4354_sticky_duration_ttl_ms": .int(1_000)],
            sticky: StickyInfo(durationMs: 3_600_000))
        let decrypted = await bob.decryptRoomEvent(wire, in: room)
        #expect(decrypted?.sticky == StickyInfo(durationMs: 3_600_000))
        #expect(decrypted?.stickyDurationRemainingMs == 1_000)
    }

    struct ProvenanceCase: Sendable, CustomTestStringConvertible {
        var name: String
        /// Olm-validated origin of the room key, if any.
        var olmOrigin: OlmOrigin?
        var testDescription: String { name }
    }

    static let provenanceCases: [ProvenanceCase] = [
        ProvenanceCase(name: "room key without a validated origin", olmOrigin: nil),
        ProvenanceCase(
            name: "room key received over Olm",
            olmOrigin: OlmOrigin(curve25519: "SELFEDKEY", ed25519: "ALICEED")),
    ]

    @Test("decryption attaches the session's encryption info", arguments: provenanceCases)
    func decryptAttachesEncryptionInfo(_ c: ProvenanceCase) async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, bob, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        var key = BasicEvent(type: "m.room_key", sender: aliceUser, content: shares[0].content)
        key.olmOrigin = c.olmOrigin
        await bob.receiveRoomKey(key)
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("hi"))
        let sent = await aliceSender.sent
        let sessionId = try #require(sent[0].content["session_id"]?.stringValue)
        let wire = MessageEvent(
            type: sent[0].type, eventId: EventId(unchecked: "$e1"),
            sender: aliceUser, roomId: room, originServerTs: 1, content: sent[0].content)
        let info = try #require(await bob.decryptRoomEvent(wire, in: room)?.encryptionInfo)
        #expect(info.sessionId == sessionId)
        #expect(info.senderCurve25519 == c.olmOrigin?.curve25519)
        #expect(info.senderEd25519 == c.olmOrigin?.ed25519)
        #expect(info.hasKnownOrigin == (c.olmOrigin != nil))
        #expect(!info.isForwarded)
        #expect(await bob.sessionOrigin(roomId: room, sessionId: sessionId)?.senderKey
            == c.olmOrigin?.curve25519)
        // Encryption info is local metadata: it never reaches the JSON.
        let json = try JSONEncoder().encode(try #require(await bob.decryptRoomEvent(wire, in: room)))
        #expect(!String(decoding: json, as: UTF8.self).contains("session_id"))
    }

    @Test("encryptContent returns a decryptable envelope without sending")
    func encryptWithoutSend() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, bob, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser, content: shares[0].content))
        let envelope = try await alice.encryptContent(
            room, ["msc4354_sticky_key": AnyCodable.string("m1")], eventType: "m.rtc.member",
            deviceId: DeviceId("ALICE"))
        #expect(await aliceSender.sent.isEmpty)
        #expect(envelope["algorithm"] == .string("m.megolm.v1.aes-sha2"))
        #expect(envelope["device_id"] == .string("ALICE"))
        let wire = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$d1"),
            sender: aliceUser, roomId: room, originServerTs: 1, content: envelope)
        let decrypted = await bob.decryptRoomEvent(wire, in: room)
        #expect(decrypted?.type == "m.rtc.member")
        #expect(decrypted?.content["msc4354_sticky_key"] == .string("m1"))
    }

    @Test("encrypted send forwards the sticky duration to the envelope")
    func encryptedSendSticky() async throws {
        let (room, _, _) = try roomFixture()
        let (alice, _, _, sender) = try wirePair()
        _ = try await alice.sendEncryptedContent(
            room, ["msc4354_sticky_key": AnyCodable.string("m1")], eventType: "m.rtc.member",
            stickyDurationMs: 3_600_000)
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("plain"))
        #expect(await sender.stickyDurations == [3_600_000, nil])
    }

    @Test("sender decrypts its own sent events, in order")
    func selfDecrypt() async throws {
        let (room, aliceUser, _) = try roomFixture()
        let (alice, _, _, sender) = try wirePair()
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("hello self"))
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("hello again"))
        let sent = await sender.sent
        #expect(sent.count == 2)
        for (index, body) in ["hello self", "hello again"].enumerated() {
            let wire = MessageEvent(
                type: sent[index].type,
                eventId: EventId(unchecked: "$e\(index)"),
                sender: aliceUser, roomId: room, originServerTs: 1,
                content: sent[index].content)
            let decrypted = await alice.decryptRoomEvent(wire, in: room)
            #expect(decrypted?.type == "m.room.message")
            #expect(decrypted?.content["body"] == .string(body))
            #expect(decrypted?.sender == aliceUser)
        }
    }

    @Test("decrypt without a session returns nil; clear events pass through")
    func noSession() async throws {
        let (room, aliceUser, _) = try roomFixture()
        let (_, bob, _, _) = try wirePair()
        let wire = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$e"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: [
                "algorithm": .string("m.megolm.v1.aes-sha2"),
                "session_id": .string("unknown"),
                "ciphertext": .string("AAAA"),
            ])
        #expect(await bob.decryptRoomEvent(wire, in: room) == nil)
        let clear = MessageEvent(
            type: "m.room.message", eventId: EventId(unchecked: "$e2"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: ["body": .string("plain")])
        #expect(await bob.decryptRoomEvent(clear, in: room) == clear)
    }

    @Test("malformed room_key is ignored")
    func malformedKey() async throws {
        let (_, aliceUser, _) = try roomFixture()
        let (_, bob, _, _) = try wirePair()
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: ["session_id": .string("x")]))
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room.member", sender: aliceUser, content: [:]))
    }

    @Test("ensureShared shares once; rotate re-arms")
    func ensureSharedOnce() async throws {
        let (room, _, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.ensureShared(roomId: room, users: [bobUser])
        try await alice.ensureShared(roomId: room, users: [bobUser])
        #expect(await aliceSharer.shares.count == 1)
        await alice.rotateOutbound(roomId: room)
        try await alice.ensureShared(roomId: room, users: [bobUser])
        #expect(await aliceSharer.shares.count == 2)
    }

    @Test("failed device lookup does not mark a room shared")
    func failedDeviceLookupRetriesShare() async throws {
        let (room, _, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        await aliceSharer.failNextDeviceQueries()

        try await alice.ensureShared(roomId: room, users: [bobUser])
        #expect(await aliceSharer.shares.isEmpty)

        try await alice.ensureShared(roomId: room, users: [bobUser])
        #expect(await aliceSharer.shares.count == 1)
    }

    /// Share through `ensureShared`, send one message, and return the
    /// session ID that encrypted it.
    private func sendRotating(
        _ alice: RoomCrypto, _ sender: FakeRoomSender, room: RoomId,
        users: [UserId]
    ) async throws -> String {
        try await alice.ensureShared(roomId: room, users: users)
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("m"))
        return try #require(await sender.sent.last?.content["session_id"]?.stringValue)
    }

    @Test("a member leaving retires the session; a joiner gets it from now on")
    func rotatesOnMembershipChange() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let carolUser = UserId(unchecked: "@carol:x")
        let (alice, _, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([
            aliceUser.value: ["A2"], bobUser.value: ["BOB"], carolUser.value: ["CAROL"],
        ])
        let first = try await sendRotating(
            alice, aliceSender, room: room, users: [aliceUser, bobUser])

        // Carol joins: same session, shared with her alone.
        let sharesBefore = await aliceSharer.shares.count
        let afterJoin = try await sendRotating(
            alice, aliceSender, room: room, users: [aliceUser, bobUser, carolUser])
        #expect(afterJoin == first)
        let joinShares = await aliceSharer.shares.dropFirst(sharesBefore)
        #expect(joinShares.map(\.user) == [carolUser.value])

        // Bob leaves: a new session reaches the remaining members only.
        let sharesBeforeLeave = await aliceSharer.shares.count
        let afterLeave = try await sendRotating(
            alice, aliceSender, room: room, users: [aliceUser, carolUser])
        #expect(afterLeave != first)
        let leaveShares = await aliceSharer.shares.dropFirst(sharesBeforeLeave)
        #expect(Set(leaveShares.map(\.user)) == [aliceUser.value, carolUser.value])
        #expect(leaveShares.allSatisfy {
            $0.content["session_id"]?.stringValue == afterLeave
        })
    }

    @Test("a new device of a member gets the current session, only once")
    func sharesWithNewDevices() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"], aliceUser.value: ["A1", "A2"]])
        let first = try await sendRotating(
            alice, aliceSender, room: room, users: [aliceUser, bobUser])
        let before = await aliceSharer.shares.count

        // Bob and Alice each sign in on a new device.
        await aliceSharer.setDevices([
            bobUser.value: ["BOB", "BOB2"], aliceUser.value: ["A1", "A2", "A3"],
        ])
        let second = try await sendRotating(
            alice, aliceSender, room: room, users: [aliceUser, bobUser])
        #expect(second == first)
        let added = await aliceSharer.shares.dropFirst(before)
        #expect(Set(added.map { "\($0.user)/\($0.devices.joined())" })
            == ["\(bobUser.value)/BOB2", "\(aliceUser.value)/A3"])
        #expect(added.allSatisfy { $0.content["session_id"]?.stringValue == first })

        // The next send has nothing new to share.
        _ = try await sendRotating(
            alice, aliceSender, room: room, users: [aliceUser, bobUser])
        #expect(await aliceSharer.shares.count == before + 2)
    }

    @Test("our own current device is never a share target")
    func skipsOwnDevice() async throws {
        let (room, aliceUser, _) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([aliceUser.value: ["A1", "A2"]])
        try await alice.ensureShared(
            roomId: room, users: [aliceUser], excludingDevice: DeviceId("A1"))
        let shares = await aliceSharer.shares
        #expect(shares.map(\.devices) == [["A2"]])
        try await alice.ensureShared(
            roomId: room, users: [aliceUser], excludingDevice: DeviceId("A1"))
        #expect(await aliceSharer.shares.count == 1)
    }

    @Test("a removed device retires the session")
    func rotatesWhenDeviceRemoved() async throws {
        let (room, _, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB", "BOB2"]])
        let first = try await sendRotating(alice, aliceSender, room: room, users: [bobUser])
        let before = await aliceSharer.shares.count
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        let second = try await sendRotating(alice, aliceSender, room: room, users: [bobUser])
        #expect(second != first)
        let reshared = await aliceSharer.shares.dropFirst(before)
        #expect(reshared.map(\.devices) == [["BOB"]])
        #expect(reshared.allSatisfy { $0.content["session_id"]?.stringValue == second })
    }

    @Test("a failed device lookup neither rotates nor reshares")
    func lookupFailureLeavesSessionAlone() async throws {
        let (room, _, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        let first = try await sendRotating(alice, aliceSender, room: room, users: [bobUser])
        await aliceSharer.failNextDeviceQueries()
        let second = try await sendRotating(alice, aliceSender, room: room, users: [bobUser])
        #expect(second == first)
        #expect(await aliceSharer.shares.count == 1)
    }

    @Test("sessions rotate at the default message limit")
    func rotatesAtDefaultMessageLimit() async throws {
        let (room, _, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        let first = try await sendRotating(alice, aliceSender, room: room, users: [bobUser])
        for _ in 1..<100 {
            #expect(try await sendRotating(
                alice, aliceSender, room: room, users: [bobUser]) == first)
        }
        #expect(try await sendRotating(
            alice, aliceSender, room: room, users: [bobUser]) != first)
    }

    @Test("sessions rotate at the room's own limits, loaded once")
    func rotatesAtRoomLimits() async throws {
        let (room, _, bobUser) = try roomFixture()
        let date = TestDate(Date(timeIntervalSince1970: 1_000))
        let sharer = FakeSharer()
        let sender = FakeRoomSender()
        let alice = RoomCrypto(sharer: sharer, sender: sender, now: { date.value })
        await sharer.setDevices([bobUser.value: ["BOB"]])
        let lookups = SeenBox()
        await alice.setRotationPolicyProvider { roomId in
            lookups.append(RoomCrypto.UnknownSession(
                roomId: roomId, sessionId: "", sender: bobUser))
            return RoomCrypto.RotationPolicy(content: [
                "rotation_period_ms": .int(60_000), "rotation_period_msgs": .int(3),
            ])
        }
        let first = try await sendRotating(alice, sender, room: room, users: [bobUser])
        #expect(try await sendRotating(alice, sender, room: room, users: [bobUser]) == first)
        #expect(try await sendRotating(alice, sender, room: room, users: [bobUser]) == first)
        // Three messages sent: the message limit retires it.
        let second = try await sendRotating(alice, sender, room: room, users: [bobUser])
        #expect(second != first)
        // The age limit retires it too.
        date.advance(by: 61)
        #expect(try await sendRotating(alice, sender, room: room, users: [bobUser]) != second)
        #expect(lookups.count == 1)
    }

    @Test("rotation limits default when absent or invalid")
    func rotationPolicyParsing() {
        #expect(RoomCrypto.RotationPolicy(content: [:]) == .default)
        #expect(RoomCrypto.RotationPolicy(content: [
            "rotation_period_ms": .int(0), "rotation_period_msgs": .int(-5),
        ]) == .default)
        #expect(RoomCrypto.RotationPolicy(content: [
            "rotation_period_ms": .int(1_000), "rotation_period_msgs": .int(7),
        ]) == RoomCrypto.RotationPolicy(periodMs: 1_000, messages: 7))
    }

    @Test("unknown-session key requests use cooldown and per-launch cap")
    func keyRequestCooldown() async throws {
        let (room, _, _) = try roomFixture()
        let date = TestDate(Date(timeIntervalSince1970: 1_000))
        let crypto = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender(),
            now: { date.value })
        let session = MegolmSession.create()
        let sessionId = session.id

        #expect(await crypto.claimUnknownSession(
            roomId: room, sessionId: sessionId) == true)
        #expect(await crypto.claimUnknownSession(
            roomId: room, sessionId: sessionId) == false)
        await crypto.receiveRoomKey(BasicEvent(
            type: RoomCrypto.roomKeyType, sender: UserId(unchecked: "@bob:x"),
            content: [
                "algorithm": .string(RoomCrypto.megolmAlgorithm),
                "room_id": .string(room.value),
                "session_id": .string(sessionId),
                "session_key": .string(Primitives.base64UnpaddedEncode(
                    try session.sessionKey())),
            ]))
        #expect(await crypto.claimUnknownSession(
            roomId: room, sessionId: sessionId) == true)
        #expect(await crypto.claimUnknownSession(
            roomId: room, sessionId: sessionId) == false)
        date.advance(by: 120)
        #expect(await crypto.claimUnknownSession(
            roomId: room, sessionId: sessionId) == true)
        date.advance(by: 120)
        #expect(await crypto.claimUnknownSession(
            roomId: room, sessionId: sessionId) == false)
    }

    @Test("decryption failures expose details and clear after recovery")
    func decryptionFailureDetails() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, aliceSender) = try wirePair()
        let bob = RoomCrypto(sharer: FakeSharer(), sender: FakeRoomSender())
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        _ = try await alice.sendEncryptedContent(
            room, MessageContent.markdown("recover me"))
        let sent = await aliceSender.sent[0]
        let event = MessageEvent(
            type: sent.type, eventId: EventId(unchecked: "$failure"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent.content)

        #expect(await bob.decryptRoomEvent(event, in: room) == nil)
        let failure = await bob.decryptionFailure(
            roomId: room, eventId: event.eventId)
        #expect(failure?.reason == .unknownSession)
        #expect(failure?.sessionId == sent.content["session_id"]?.stringValue)

        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: shares[0].content))
        #expect(
            await bob.decryptRoomEvent(event, in: room)?.content["body"]
                == .string("recover me"))
        #expect(await bob.decryptionFailure(
            roomId: room, eventId: event.eventId) == nil)
    }

    @Test("malformed encrypted events expose malformed-envelope diagnostics")
    func malformedEnvelopeFailure() async throws {
        let (room, aliceUser, _) = try roomFixture()
        let (_, bob, _, _) = try wirePair()
        let event = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$malformed"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: ["session_id": .string("sess")])

        #expect(await bob.decryptRoomEvent(event, in: room) == nil)
        let failure = await bob.decryptionFailure(
            roomId: room, eventId: event.eventId)
        #expect(failure?.reason == .malformedEnvelope)
        #expect(failure?.sessionId == "sess")
    }

    @Test("crypto and plaintext parse failures expose distinct diagnostics")
    func decryptFailureReasons() async throws {
        let (room, aliceUser, _) = try roomFixture()
        let receiver = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender())
        let invalidCipherSession = MegolmSession.create()
        let invalidCipherSessionId = invalidCipherSession.id
        try await receiver.importSession(
            roomId: room, sessionId: invalidCipherSessionId,
            export: invalidCipherSession.export())
        let invalidCipher = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$bad-crypto"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: [
                "session_id": .string(invalidCipherSessionId),
                "ciphertext": .string(
                    Primitives.base64UnpaddedEncode(Data([1, 2, 3]))),
            ])
        #expect(await receiver.decryptRoomEvent(invalidCipher, in: room) == nil)
        #expect(await receiver.decryptionFailure(
            roomId: room, eventId: invalidCipher.eventId)?.reason == .cryptoFailure)

        var nonJSONSession = MegolmSession.create()
        let nonJSONSessionId = nonJSONSession.id
        let nonJSONExport = nonJSONSession.export()
        let ciphertext = try nonJSONSession.encrypt(Data("not json".utf8))
        try await receiver.importSession(
            roomId: room, sessionId: nonJSONSessionId,
            export: nonJSONExport)
        let nonJSON = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$not-json"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: [
                "session_id": .string(nonJSONSessionId),
                "ciphertext": .string(Primitives.base64UnpaddedEncode(ciphertext)),
            ])
        #expect(await receiver.decryptRoomEvent(nonJSON, in: room) == nil)
        #expect(await receiver.decryptionFailure(
            roomId: room, eventId: nonJSON.eventId)?.reason == .nonJSONPlaintext)
    }

    @Test("inbound sessions persist across restore")
    func persistence() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        let keystore = InMemoryKeyStore()
        let bob = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender(),
            keystore: keystore)
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: shares[0].content))
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("persistent"))
        // Coalesced writes land on flush, not per import (see
        // `PersistCoalescer`): settle before simulating restart.
        await bob.flushCryptoState()
        // Fresh actor, same keystore: inbound session restored.
        let revived = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender(),
            keystore: keystore)
        await revived.restore()
        let sent = await aliceSender.sent
        let wire = MessageEvent(
            type: sent[0].type, eventId: EventId(unchecked: "$e9"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent[0].content)
        let decrypted = await revived.decryptRoomEvent(wire, in: room)
        #expect(decrypted?.content["body"] == .string("persistent"))
    }

    @Test("received keys record their Olm origin and track backup state")
    func originAndBackupTracking() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        let keystore = InMemoryKeyStore()
        let bob = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender(), keystore: keystore)
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser, content: shares[0].content,
            olmOrigin: OlmOrigin(curve25519: "ALICECURVE", ed25519: "ALICEED")))

        let pending = await bob.sessionsPendingBackup(version: "1", limit: 10)
        #expect(pending.count == 1)
        #expect(pending.first?.origin == SessionOrigin(
            senderKey: "ALICECURVE", claimedEd25519: "ALICEED"))
        await bob.markBackedUp(pending, version: "1")
        #expect(await bob.sessionsPendingBackup(version: "1", limit: 10).isEmpty)
        // A new backup version starts over.
        #expect(await bob.sessionsPendingBackup(version: "2", limit: 10).count == 1)

        await bob.flushCryptoState()
        let revived = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender(), keystore: keystore)
        await revived.restore()
        #expect(await revived.sessionsPendingBackup(version: "1", limit: 10).isEmpty)
        #expect(await revived.sessionsPendingBackup(version: "2", limit: 10).first?.origin
            == pending.first?.origin)
    }

    @Test("forwarded keys take their creator from the content and chain the forwarder")
    func forwardedOrigin() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        let base = shares[0].content
        let forwardedContent = base.merging([
            "sender_key": .string("CREATORCURVE"),
            "sender_claimed_ed25519_key": .string("CREATORED"),
            "forwarding_curve25519_key_chain": .array([.string("HOPONE")]),
        ]) { $1 }

        let sessionId = try #require(base["session_id"]?.stringValue)
        let bob = RoomCrypto(sharer: FakeSharer(), sender: FakeRoomSender())
        _ = await bob.claimUnknownSession(roomId: room, sessionId: sessionId)
        await bob.receiveRoomKey(BasicEvent(
            type: "m.forwarded_room_key", sender: aliceUser, content: forwardedContent,
            olmOrigin: OlmOrigin(curve25519: "FORWARDERCURVE", ed25519: "FORWARDERED")))
        #expect(await bob.sessionsPendingBackup(version: "1", limit: 10).first?.origin
            == SessionOrigin(
                senderKey: "CREATORCURVE", claimedEd25519: "CREATORED",
                forwardingChain: ["HOPONE", "FORWARDERCURVE"]))

        // A forward that omits attribution cannot be backed up.
        let carol = RoomCrypto(sharer: FakeSharer(), sender: FakeRoomSender())
        _ = await carol.claimUnknownSession(roomId: room, sessionId: sessionId)
        await carol.receiveRoomKey(BasicEvent(
            type: "m.forwarded_room_key", sender: aliceUser, content: base,
            olmOrigin: OlmOrigin(curve25519: "FORWARDERCURVE", ed25519: "FORWARDERED")))
        #expect(await carol.sessionsPendingBackup(version: "1", limit: 10).isEmpty)
    }

    @Test("room keys that are mislabeled, unsigned, or unrequested are rejected")
    func rejectsUntrustedRoomKeys() async throws {
        let (room, aliceUser, _) = try roomFixture()
        var origin = MegolmSession.create()
        let signed = try origin.sessionKey()
        _ = try origin.encrypt(megolmPayload("x", room))
        let export = origin.export()
        func content(
            sessionId: String, blob: Data
        ) -> [String: AnyCodable] {
            [
                "algorithm": .string(RoomCrypto.megolmAlgorithm),
                "room_id": .string(room.value),
                "session_id": .string(sessionId),
                "session_key": .string(Primitives.base64UnpaddedEncode(blob)),
            ]
        }
        let crypto = RoomCrypto(sharer: FakeSharer(), sender: FakeRoomSender())

        // A blob filed under another session's ID would shadow it.
        #expect(await crypto.receiveRoomKey(BasicEvent(
            type: RoomCrypto.roomKeyType, sender: aliceUser,
            content: content(sessionId: MegolmSession.create().id, blob: signed))) == nil)
        // Direct shares must be signed.
        #expect(await crypto.receiveRoomKey(BasicEvent(
            type: RoomCrypto.roomKeyType, sender: aliceUser,
            content: content(sessionId: origin.id, blob: export))) == nil)
        // Forwards are only accepted for sessions we asked about.
        let forward = BasicEvent(
            type: RoomCrypto.forwardedRoomKeyType, sender: aliceUser,
            content: content(sessionId: origin.id, blob: export))
        #expect(await crypto.receiveRoomKey(forward) == nil)
        #expect(await crypto.backupExports().isEmpty)

        _ = await crypto.claimUnknownSession(roomId: room, sessionId: origin.id)
        #expect(await crypto.receiveRoomKey(forward) == room)
        #expect(await crypto.backupExports().count == 1)
    }

    @Test("encrypted events decrypt with the type they were sent as")
    func innerEventType() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, bob, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: try #require(shares.first).content))

        let poll = PollStartContent(
            question: "Lunch?", kind: .disclosed, maxSelections: 1,
            answers: [.init(id: "0", text: "Pizza")])
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("hi"))
        _ = try await alice.sendEncryptedContent(
            room, poll, eventType: EventType.pollStart.rawValue)
        let sent = await aliceSender.sent
        var types: [String] = []
        for (index, event) in sent.enumerated() {
            let decrypted = await bob.decryptRoomEvent(
                MessageEvent(
                    type: event.type, eventId: EventId(unchecked: "$t\(index)"),
                    sender: aliceUser, roomId: room, originServerTs: index,
                    content: event.content),
                in: room)
            types.append(decrypted?.type ?? "undecryptable")
        }
        #expect(types == ["m.room.message", "m.poll.start"])
    }

    @Test("a relation is repeated in the clear for the server")
    func relationRepeatedInClear() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, bob, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: try #require(shares.first).content))
        let target = EventId(unchecked: "$target:x")

        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("plain"))
        _ = try await alice.sendEncryptedContent(
            room, MessageContent.markdown("in thread", relatesTo: .thread(root: target)))
        _ = try await alice.sendEncryptedContent(
            room, EditContent.markdown(editing: target, "edited"))
        let sent = await aliceSender.sent
        #expect(sent.count == 3)
        // No relation, nothing extra in the clear.
        #expect(sent[0].content["m.relates_to"] == nil)
        // Relations name their kind and target.
        let thread = try #require(sent[1].content["m.relates_to"]?.objectValue)
        #expect(thread["rel_type"]?.stringValue == "m.thread")
        #expect(thread["event_id"]?.stringValue == target.value)
        let edit = try #require(sent[2].content["m.relates_to"]?.objectValue)
        #expect(edit["rel_type"]?.stringValue == "m.replace")
        #expect(edit["event_id"]?.stringValue == target.value)

        // The payload still carries the relation for recipients.
        let decrypted = await bob.decryptRoomEvent(
            MessageEvent(
                type: sent[1].type, eventId: EventId(unchecked: "$thread"),
                sender: aliceUser, roomId: room, originServerTs: 1,
                content: sent[1].content),
            in: room)
        #expect(decrypted?.content["m.relates_to"]?.objectValue?["rel_type"]?.stringValue
            == "m.thread")
    }

    /// A session received without an origin, with messages to decrypt.
    private struct LegacySession {
        var crypto: RoomCrypto
        var sharer: FakeSharer
        var id: String
        var room: RoomId
        var wires: [Data]

        func event(_ index: Int, senderKey: String?) -> MessageEvent {
            var content: [String: AnyCodable] = [
                "session_id": .string(id),
                "ciphertext": .string(Primitives.base64UnpaddedEncode(wires[index])),
            ]
            if let senderKey { content["sender_key"] = .string(senderKey) }
            return MessageEvent(
                type: "m.room.encrypted", eventId: EventId(unchecked: "$l\(index)"),
                sender: UserId(unchecked: "@alice:x"), roomId: room,
                originServerTs: index, content: content)
        }

        /// Wait for the background attribution to land (or give up).
        func origin() async -> SessionOrigin? {
            for _ in 0..<200 {
                if let origin = await crypto.backupExports().first?.origin { return origin }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return nil
        }
    }

    private func legacySession(
        origin: SessionOrigin? = nil
    ) async throws -> LegacySession {
        let room = RoomId(unchecked: "!room:x")
        var outbound = MegolmSession.create()
        let export = outbound.export()
        let wires = try (0..<3).map { try outbound.encrypt(megolmPayload("m\($0)", room)) }
        let sharer = FakeSharer()
        let crypto = RoomCrypto(sharer: sharer, sender: FakeRoomSender())
        try await crypto.importSession(
            roomId: room, sessionId: outbound.id, export: export, origin: origin)
        return LegacySession(
            crypto: crypto, sharer: sharer, id: outbound.id, room: room, wires: wires)
    }

    @Test("a held session without an origin learns it from a decrypted event")
    func attributesLegacySession() async throws {
        let legacy = try await legacySession()
        await legacy.sharer.publishDevice(
            user: "@alice:x", curve25519: "ALICECURVE", ed25519: "ALICEED")
        #expect(await legacy.crypto.decryptRoomEvent(
            legacy.event(0, senderKey: "ALICECURVE"), in: legacy.room) != nil)
        #expect(await legacy.origin()
            == SessionOrigin(senderKey: "ALICECURVE", claimedEd25519: "ALICEED"))
        // Attributed sessions are then uploadable.
        let progress = await legacy.crypto.backupProgress(version: "1")
        #expect((progress.pending, progress.unattributed) == (1, 0))
    }

    @Test("events from before the Curve25519 fix attribute through their Ed25519 key")
    func attributesThroughEd25519() async throws {
        let legacy = try await legacySession()
        await legacy.sharer.publishDevice(
            user: "@alice:x", curve25519: "ALICECURVE", ed25519: "ALICEED")
        #expect(await legacy.crypto.decryptRoomEvent(
            legacy.event(0, senderKey: "ALICEED"), in: legacy.room) != nil)
        #expect(await legacy.origin()
            == SessionOrigin(senderKey: "ALICECURVE", claimedEd25519: "ALICEED"))
    }

    @Test("a sender key no published device owns is not recorded, and not asked again")
    func unknownDeviceStaysUnattributed() async throws {
        let legacy = try await legacySession()
        #expect(await legacy.crypto.decryptRoomEvent(
            legacy.event(0, senderKey: "FORGEDKEY"), in: legacy.room) != nil)
        #expect(await legacy.crypto.decryptRoomEvent(
            legacy.event(1, senderKey: "FORGEDKEY"), in: legacy.room) != nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await legacy.crypto.backupExports().first?.origin == nil)
        #expect(await legacy.sharer.deviceKeyLookups == ["@alice:x|FORGEDKEY"])
    }

    @Test("a failed lookup is retried on a later event")
    func failedLookupRetries() async throws {
        let legacy = try await legacySession()
        await legacy.sharer.publishDevice(
            user: "@alice:x", curve25519: "ALICECURVE", ed25519: "ALICEED")
        await legacy.sharer.failNextDeviceKeyLookups()
        _ = await legacy.crypto.decryptRoomEvent(
            legacy.event(0, senderKey: "ALICECURVE"), in: legacy.room)
        for _ in 0..<200 where await legacy.sharer.deviceKeyLookups.isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(await legacy.crypto.backupExports().first?.origin == nil)
        _ = await legacy.crypto.decryptRoomEvent(
            legacy.event(1, senderKey: "ALICECURVE"), in: legacy.room)
        #expect(await legacy.origin() != nil)
        #expect(await legacy.sharer.deviceKeyLookups.count == 2)
    }

    @Test("no lookup happens when the origin is known or the event names no key")
    func attributionSkipped() async throws {
        let known = SessionOrigin(senderKey: "KNOWN", claimedEd25519: "KNOWNED")
        let withOrigin = try await legacySession(origin: known)
        _ = await withOrigin.crypto.decryptRoomEvent(
            withOrigin.event(0, senderKey: "KNOWN"), in: withOrigin.room)
        let noKey = try await legacySession()
        _ = await noKey.crypto.decryptRoomEvent(
            noKey.event(0, senderKey: nil), in: noKey.room)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await withOrigin.sharer.deviceKeyLookups.isEmpty)
        #expect(await noKey.sharer.deviceKeyLookups.isEmpty)
        #expect(await withOrigin.crypto.backupExports().first?.origin == known)
        #expect(await noKey.crypto.backupExports().first?.origin == nil)
    }

    @Test("own sessions are attributed to this device")
    func ownSessionOrigin() async throws {
        let (room, _, _) = try roomFixture()
        let (alice, _, _, _) = try wirePair()
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("mine"))
        #expect(await alice.sessionsPendingBackup(version: "1", limit: 10).first?.origin
            == SessionOrigin(senderKey: "SELFEDKEY", claimedEd25519: "SELFEDKEY-ed25519"))
    }

    @Test("a held session replaced by an earlier state is pending again")
    func earlierStateRequeues() async throws {
        let room = RoomId(unchecked: "!room:x")
        var origin = MegolmSession.create()
        let early = origin.export()
        for _ in 0..<3 { _ = try origin.encrypt(Data("x".utf8)) }
        let late = origin.export()
        let crypto = RoomCrypto(sharer: FakeSharer(), sender: FakeRoomSender())
        let sessionOrigin = SessionOrigin(senderKey: "C", claimedEd25519: "E")
        try await crypto.importSession(
            roomId: room, sessionId: origin.id, export: late, origin: sessionOrigin)
        let first = await crypto.sessionsPendingBackup(version: "1", limit: 10)
        await crypto.markBackedUp(first, version: "1")
        #expect(await crypto.sessionsPendingBackup(version: "1", limit: 10).isEmpty)
        try await crypto.importSession(
            roomId: room, sessionId: origin.id, export: early, origin: sessionOrigin)
        #expect(await crypto.sessionsPendingBackup(version: "1", limit: 10).count == 1)
    }

    @Test("sessions persisted by earlier builds restore without an origin")
    func legacyStoreFormat() async throws {
        let room = RoomId(unchecked: "!room:x")
        var outbound = MegolmSession.create()
        let export = outbound.export()
        let wire = try outbound.encrypt(try megolmPayload("legacy", room))
        let keystore = InMemoryKeyStore()
        try await keystore.save(
            JSONEncoder().encode([
                "\(room.value)|\(outbound.id)": Primitives.base64UnpaddedEncode(export)
            ]),
            for: KeyStoreKey(service: "MatrixKit.RoomCrypto", account: "megolm"))
        let crypto = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender(), keystore: keystore)
        await crypto.restore()
        let event = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$l"),
            sender: UserId(unchecked: "@alice:x"), roomId: room, originServerTs: 1,
            content: [
                "session_id": .string(outbound.id),
                "ciphertext": .string(Primitives.base64UnpaddedEncode(wire)),
            ])
        #expect(await crypto.decryptRoomEvent(event, in: room)?.content["body"]
            == .string("legacy"))
        #expect(await crypto.sessionsPendingBackup(version: "1", limit: 10).isEmpty)
    }

    @Test("bursty imports collapse into one keystore write")
    func importsCoalescePersists() async throws {
        let (_, aliceUser, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        let store = CountingKeyStore()
        let bob = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender(),
            keystore: store)
        // Distinct sessions per room so every import stores.
        for i in 0..<5 {
            let room = RoomId(unchecked: "!room\(i):x")
            try await alice.shareRoomKey(roomId: room, users: [bobUser])
            let shares = await aliceSharer.shares
            let share = try #require(shares.last)
            await bob.receiveRoomKey(BasicEvent(
                type: "m.room_key", sender: aliceUser,
                content: share.content))
        }
        await bob.flushCryptoState()
        #expect(await store.saves == 1)
    }

    @Test("megolm share over Olm-encrypted to-device round trips")
    func megolmOverOlm() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let keys = FakeKeys()
        let aliceOut = FakeSender()
        let bobOut = FakeSender()
        let aliceConn = OlmConnector(keys: keys, sender: aliceOut)
        try await aliceConn.configure(
            identity: .generate(), userId: aliceUser,
            deviceId: DeviceId("ALICE"))
        try await aliceConn.ensureKeys()
        let bobConn = OlmConnector(keys: keys, sender: bobOut)
        try await bobConn.configure(
            identity: .generate(), userId: bobUser,
            deviceId: DeviceId("BOB"))
        try await bobConn.ensureKeys()

        let aliceSender = FakeRoomSender()
        let alice = RoomCrypto(sharer: aliceConn, sender: aliceSender)
        let bob = RoomCrypto(
            sharer: bobConn, sender: FakeRoomSender())

        // Share Alice's outbound Megolm session with Bob over Olm,
        // pumping the wire peer-to-peer like the homeserver would.
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let fresh = Array(await aliceOut.sent)
        #expect(!fresh.isEmpty)
        for entry in fresh {
            #expect(entry.type == "m.room.encrypted")
        }
        let inners = await bobConn.decrypt(fresh.map {
            BasicEvent(type: $0.type, sender: aliceUser, content: $0.content)
        })
        #expect(inners.count == 1)
        #expect(inners[0].type == "m.room_key")
        await bob.receiveRoomKey(inners[0])

        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("hello over olm-shared key"))
        let sent = await aliceSender.sent
        #expect(sent.count == 1)
        let wire = MessageEvent(
            type: sent[0].type, eventId: EventId(unchecked: "$e1"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent[0].content)
        let decrypted = await bob.decryptRoomEvent(wire, in: room)
        #expect(decrypted?.type == "m.room.message")
        #expect(decrypted?.content["body"] == .string("hello over olm-shared key"))
    }

    @Test("unknown session fires one key request; key arrival re-arms")
    func keyRequestOnce() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let alice = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender())
        await alice.setLocalUserId(aliceUser)
        let outbound = MegolmSession.create()
        let sessId = outbound.id
        let box = SeenBox()
        await alice.setUnknownSessionHandler({ box.append($0) })
        let wire = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$e"),
            sender: bobUser, roomId: room, originServerTs: 1,
            content: [
                "session_id": .string(sessId),
                "ciphertext": .string("AAAA"),
            ])
        #expect(await alice.decryptRoomEvent(wire, in: room) == nil)
        #expect(await alice.decryptRoomEvent(wire, in: room) == nil)
        #expect(box.count == 1)
        #expect(box.first?.sessionId == sessId)
        #expect(box.first?.sender == bobUser)
        // Own sends never request (self-decrypt is registered at send).
        let ownWire = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$e2"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: [
                "session_id": .string("sessOwn"),
                "ciphertext": .string("AAAA"),
            ])
        #expect(await alice.decryptRoomEvent(ownWire, in: room) == nil)
        #expect(box.count == 1)
        // Key arrival re-arms: a later re-loss requests again.
        let blob = try outbound.sessionKey()
        await alice.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: bobUser,
            content: [
                "algorithm": .string("m.megolm.v1.aes-sha2"),
                "room_id": .string(room.value),
                "session_id": .string(sessId),
                "session_key": .string(
                    Primitives.base64UnpaddedEncode(blob)),
            ]))
        #expect(await alice.claimUnknownSession(
            roomId: room, sessionId: sessId))
    }

    @Test("served request ids dedupe")
    func serveDedupe() async throws {
        let (room, _, _) = try roomFixture()
        let alice = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender())
        #expect(await alice.claimServedRequest("r1") == true)
        #expect(await alice.claimServedRequest("r1") == false)
        #expect(RoomCrypto.keyRequestContent(
            requestId: "r1", deviceId: DeviceId("ALICE"),
            roomId: room, sessionId: "s")["requesting_device_id"]
            == .string("ALICE"))
    }

    @Test("shareCurrentSession targets explicit devices")
    func targetedShare() async throws {
        let (room, _, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB", "BOB2"]])
        try await alice.shareCurrentSession(
            roomId: room, to: bobUser, devices: [DeviceId("BOB2")])
        let shares = await aliceSharer.shares
        #expect(shares.count == 1)
        #expect(shares[0].devices == ["BOB2"])
        #expect(shares[0].content["session_id"]?.stringValue != nil)
    }

    @Test("shareRoomKey includes self devices minus the excluded one")
    func selfShare() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        await aliceSharer.setDevices([
            aliceUser.value: ["ALICE", "ALICE2"],
            bobUser.value: ["BOB"],
        ])
        // Own other devices must get the session or they show UTD for
        // our messages; only our current device is skipped.
        try await alice.shareRoomKey(
            roomId: room, users: [aliceUser, bobUser],
            excludingDevice: DeviceId("ALICE"))
        let shares = await aliceSharer.shares
        #expect(shares.count == 2)
        let ownShare = shares.first { $0.user == aliceUser.value }
        #expect(ownShare?.devices == ["ALICE2"])
        #expect(shares.first { $0.user == bobUser.value }?.devices == ["BOB"])
    }

    struct ReceiveOrderCase: Sendable {
        var id: String
        var heldIndex: UInt32?
        var arrivalIndex: UInt32
        var arrivalIsForwarded: Bool
        var badAlgorithm: Bool
        var expectStored: Bool
        var expectDecryptZero: Bool
    }

    static let receiveOrderCases: [ReceiveOrderCase] = [
        ReceiveOrderCase(
            id: "first share stores", heldIndex: nil, arrivalIndex: 5,
            arrivalIsForwarded: false, badAlgorithm: false,
            expectStored: true, expectDecryptZero: false),
        ReceiveOrderCase(
            id: "earlier arrival replaces", heldIndex: 5, arrivalIndex: 0,
            arrivalIsForwarded: false, badAlgorithm: false,
            expectStored: true, expectDecryptZero: true),
        ReceiveOrderCase(
            id: "later arrival kept", heldIndex: 0, arrivalIndex: 5,
            arrivalIsForwarded: false, badAlgorithm: false,
            expectStored: false, expectDecryptZero: true),
        ReceiveOrderCase(
            id: "equal arrival kept", heldIndex: 2, arrivalIndex: 2,
            arrivalIsForwarded: false, badAlgorithm: false,
            expectStored: false, expectDecryptZero: false),
        ReceiveOrderCase(
            id: "forwarded first share stores", heldIndex: nil, arrivalIndex: 2,
            arrivalIsForwarded: true, badAlgorithm: false,
            expectStored: true, expectDecryptZero: false),
        ReceiveOrderCase(
            id: "forwarded earlier replaces", heldIndex: 5, arrivalIndex: 2,
            arrivalIsForwarded: true, badAlgorithm: false,
            expectStored: true, expectDecryptZero: false),
        ReceiveOrderCase(
            id: "forwarded later kept", heldIndex: 0, arrivalIndex: 2,
            arrivalIsForwarded: true, badAlgorithm: false,
            expectStored: false, expectDecryptZero: true),
        ReceiveOrderCase(
            id: "bad algorithm ignored", heldIndex: nil, arrivalIndex: 0,
            arrivalIsForwarded: false, badAlgorithm: true,
            expectStored: false, expectDecryptZero: false),
    ]

    /// Receives keep the earliest session state: a share at or beyond
    /// the held ratchet position never regresses history, and both key
    /// event types follow the same rule.
    @Test("receiveRoomKey keeps the earliest session state", arguments: receiveOrderCases)
    func receiveKeepsEarliest(_ c: ReceiveOrderCase) async throws {
        let (room, aliceUser, _) = try roomFixture()
        // One originator lineage: exports at 0/2/5 plus the index-0
        // wire. Exports capture the pre-wire counter, so each decrypts
        // its own index and everything after it.
        var origin = MegolmSession.create()
        let sessionId = origin.id
        let export0 = try origin.sessionKey()
        let wire0 = try origin.encrypt(megolmPayload("zero", room))
        _ = try origin.encrypt(megolmPayload("one", room))
        let export2 = try origin.sessionKey()
        _ = try origin.encrypt(megolmPayload("two", room))
        _ = try origin.encrypt(megolmPayload("three", room))
        _ = try origin.encrypt(megolmPayload("four", room))
        let export5 = try origin.sessionKey()
        let blobFor: (UInt32) -> Data = {
            switch $0 {
            case 0: return export0
            case 2: return export2
            default: return export5
            }
        }
        func shareContent(_ blob: Data) -> [String: AnyCodable] {
            [
                "algorithm": .string(RoomCrypto.megolmAlgorithm),
                "room_id": .string(room.value),
                "session_id": .string(sessionId),
                "session_key": .string(
                    Primitives.base64UnpaddedEncode(blob)),
            ]
        }
        let receiver = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender())
        if let held = c.heldIndex {
            let first = await receiver.receiveRoomKey(BasicEvent(
                type: RoomCrypto.roomKeyType, sender: aliceUser,
                content: shareContent(blobFor(held))))
            #expect(first != nil)
        }
        if c.arrivalIsForwarded {
            // Forwards are accepted only for sessions we asked about.
            _ = await receiver.claimUnknownSession(roomId: room, sessionId: sessionId)
        }
        var arrival = shareContent(blobFor(c.arrivalIndex))
        if c.badAlgorithm {
            arrival["algorithm"] = .string("m.olm.v1.curve25519-aes-sha2")
        }
        let arrivalType = c.arrivalIsForwarded
            ? RoomCrypto.forwardedRoomKeyType : RoomCrypto.roomKeyType
        let result = await receiver.receiveRoomKey(BasicEvent(
            type: arrivalType, sender: aliceUser, content: arrival))
        #expect((result != nil) == c.expectStored, "row \(c.id)")
        let wireEvent = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$e0"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: [
                "session_id": .string(sessionId),
                "ciphertext": .string(
                    Primitives.base64UnpaddedEncode(wire0)),
            ])
        #expect(
            (await receiver.decryptRoomEvent(wireEvent, in: room) != nil)
                == c.expectDecryptZero,
            "row \(c.id)")
    }

    struct TooOldRequestCase: Sendable {
        var id: String
        var heldIndex: UInt32
        var wireIndex: UInt32
        var localSender: Bool
        var expectRequests: Int
    }

    static let tooOldRequestCases: [TooOldRequestCase] = [
        TooOldRequestCase(
            id: "too-old fires once", heldIndex: 5, wireIndex: 2,
            localSender: false, expectRequests: 1),
        TooOldRequestCase(
            id: "replay stays silent", heldIndex: 0, wireIndex: 0,
            localSender: false, expectRequests: 0),
        TooOldRequestCase(
            id: "own too-old stays silent", heldIndex: 5, wireIndex: 2,
            localSender: true, expectRequests: 0),
        TooOldRequestCase(
            id: "fresh decrypt stays silent", heldIndex: 0, wireIndex: 2,
            localSender: false, expectRequests: 0),
    ]

    /// Held-but-too-old sessions request the key once (a peer holding
    /// an earlier state can fill the gap); replays, own sends, and
    /// successful decrypts never request.
    @Test("too-old sessions request the key", arguments: tooOldRequestCases)
    func tooOldRequestsKey(_ c: TooOldRequestCase) async throws {
        let (room, aliceUser, _) = try roomFixture()
        var origin = MegolmSession.create()
        let sessionId = origin.id
        let export0 = try origin.sessionKey()
        let wire0 = try origin.encrypt(megolmPayload("zero", room))
        _ = try origin.encrypt(megolmPayload("one", room))
        let wire2 = try origin.encrypt(megolmPayload("two", room))
        _ = try origin.encrypt(megolmPayload("three", room))
        _ = try origin.encrypt(megolmPayload("four", room))
        let export5 = try origin.sessionKey()
        let receiver = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender())
        if c.localSender {
            await receiver.setLocalUserId(aliceUser)
        }
        let held = c.heldIndex == 0 ? export0 : export5
        let stored = await receiver.receiveRoomKey(BasicEvent(
            type: RoomCrypto.roomKeyType, sender: aliceUser,
            content: [
                "algorithm": .string(RoomCrypto.megolmAlgorithm),
                "room_id": .string(room.value),
                "session_id": .string(sessionId),
                "session_key": .string(
                    Primitives.base64UnpaddedEncode(held)),
            ]))
        #expect(stored != nil)
        let box = SeenBox()
        await receiver.setUnknownSessionHandler({ box.append($0) })
        let wireData = c.wireIndex == 0 ? wire0 : wire2
        let wireEvent = MessageEvent(
            type: "m.room.encrypted", eventId: EventId(unchecked: "$e"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: [
                "session_id": .string(sessionId),
                "ciphertext": .string(
                    Primitives.base64UnpaddedEncode(wireData)),
            ])
        // Twice, the second time as another event carrying the same
        // ciphertext: the second sighting proves the cooldown (or the
        // silent paths) rather than re-firing immediately, and a held
        // key turns it into a replay.
        var repeated = wireEvent
        repeated.eventId = EventId(unchecked: "$e-repeat")
        _ = await receiver.decryptRoomEvent(wireEvent, in: room)
        _ = await receiver.decryptRoomEvent(repeated, in: room)
        #expect(box.count == c.expectRequests, "row \(c.id)")
        let failure = await receiver.decryptionFailure(
            roomId: room, eventId: wireEvent.eventId)
        let repeatFailure = await receiver.decryptionFailure(
            roomId: room, eventId: repeated.eventId)
        if c.heldIndex == 5 && c.wireIndex == 2 {
            #expect(failure?.reason == .sessionTooOld, "row \(c.id)")
        } else {
            #expect(failure == nil, "row \(c.id)")
            #expect(repeatFailure?.reason == .replay, "row \(c.id)")
        }
    }

    @Test("an event must name the device that created the session")
    func senderKeyMustMatchOrigin() async throws {
        let (room, aliceUser, _) = try roomFixture()
        var origin = MegolmSession.create()
        let blob = try origin.sessionKey()
        let wires = try (0..<4).map { try origin.encrypt(megolmPayload("m\($0)", room)) }
        func receiver(origin known: Bool) async -> RoomCrypto {
            let crypto = RoomCrypto(sharer: FakeSharer(), sender: FakeRoomSender())
            await crypto.receiveRoomKey(BasicEvent(
                type: RoomCrypto.roomKeyType, sender: aliceUser,
                content: [
                    "algorithm": .string(RoomCrypto.megolmAlgorithm),
                    "room_id": .string(room.value),
                    "session_id": .string(origin.id),
                    "session_key": .string(Primitives.base64UnpaddedEncode(blob)),
                ],
                olmOrigin: known
                    ? OlmOrigin(curve25519: "ALICECURVE", ed25519: "ALICEED") : nil))
            return crypto
        }
        func event(_ index: Int, senderKey: String?) -> MessageEvent {
            var content: [String: AnyCodable] = [
                "session_id": .string(origin.id),
                "ciphertext": .string(Primitives.base64UnpaddedEncode(wires[index])),
            ]
            if let senderKey { content["sender_key"] = .string(senderKey) }
            return MessageEvent(
                type: "m.room.encrypted", eventId: EventId(unchecked: "$e\(index)"),
                sender: aliceUser, roomId: room, originServerTs: index, content: content)
        }

        let crypto = await receiver(origin: true)
        #expect(await crypto.decryptRoomEvent(event(0, senderKey: "ALICECURVE"), in: room) != nil)
        // Events from before the Curve25519 fix carry the Ed25519 key.
        #expect(await crypto.decryptRoomEvent(event(1, senderKey: "ALICEED"), in: room) != nil)
        #expect(await crypto.decryptRoomEvent(event(2, senderKey: nil), in: room) != nil)
        let forged = event(3, senderKey: "MALLORYCURVE")
        #expect(await crypto.decryptRoomEvent(forged, in: room) == nil)
        #expect(await crypto.decryptionFailure(
            roomId: room, eventId: forged.eventId)?.reason == .cryptoFailure)

        // Without a known origin there is nothing to compare against.
        let unknownOrigin = await receiver(origin: false)
        #expect(await unknownOrigin.decryptRoomEvent(forged, in: room) != nil)
    }

    @Test("an event claiming an index another event decrypted is a replay")
    func replayedIndexRejected() async throws {
        let (room, aliceUser, _) = try roomFixture()
        var origin = MegolmSession.create()
        let blob = try origin.sessionKey()
        let wire = try origin.encrypt(megolmPayload("once", room))
        let receiver = RoomCrypto(sharer: FakeSharer(), sender: FakeRoomSender())
        await receiver.setLocalUserId(aliceUser)
        let box = SeenBox()
        await receiver.setUnknownSessionHandler({ box.append($0) })
        await receiver.receiveRoomKey(BasicEvent(
            type: RoomCrypto.roomKeyType, sender: aliceUser,
            content: [
                "algorithm": .string(RoomCrypto.megolmAlgorithm),
                "room_id": .string(room.value),
                "session_id": .string(origin.id),
                "session_key": .string(Primitives.base64UnpaddedEncode(blob)),
            ]))
        func event(_ id: String, ts: Int) -> MessageEvent {
            MessageEvent(
                type: "m.room.encrypted", eventId: EventId(unchecked: id),
                sender: UserId(unchecked: "@bob:x"), roomId: room, originServerTs: ts,
                content: [
                    "session_id": .string(origin.id),
                    "ciphertext": .string(Primitives.base64UnpaddedEncode(wire)),
                ])
        }
        let original = event("$orig", ts: 5)
        #expect(await receiver.decryptRoomEvent(original, in: room) != nil)
        // The same event decrypts again: refreshing a timeline is not a replay.
        #expect(await receiver.decryptRoomEvent(original, in: room) != nil)
        // The same ciphertext in another event, or the same event at
        // another time, is.
        let copy = event("$copy", ts: 5)
        #expect(await receiver.decryptRoomEvent(copy, in: room) == nil)
        #expect(await receiver.decryptionFailure(
            roomId: room, eventId: copy.eventId)?.reason == .replay)
        let retimed = event("$orig", ts: 6)
        #expect(await receiver.decryptRoomEvent(retimed, in: room) == nil)
        // The rejected copies left the session intact, and no key request
        // is sent for a failure no peer can fix.
        #expect(await receiver.decryptRoomEvent(original, in: room) != nil)
        #expect(box.count == 0)
    }

    @Test("shareRequestedSession answers the requested session only")
    func shareRequested() async throws {
        let (room, _, bobUser) = try roomFixture()
        let (alice, _, aliceSharer, _) = try wirePair()
        try await alice.shareCurrentSession(
            roomId: room, to: bobUser, devices: [DeviceId("BOB")])
        let sessionId = try #require(await alice.outboundSessionId(for: room))
        let before = await aliceSharer.shares.count
        let served = try await alice.shareRequestedSession(
            roomId: room, sessionId: sessionId, to: bobUser,
            devices: [DeviceId("BOB")])
        #expect(served)
        #expect(await aliceSharer.shares.count == before + 1)
        #expect(
            await aliceSharer.shares.last?.content["session_id"]?.stringValue
                == sessionId)
        // Unknown sessions are not mis-answered with the outbound one.
        let missed = try await alice.shareRequestedSession(
            roomId: room, sessionId: "unknown", to: bobUser,
            devices: [DeviceId("BOB")])
        #expect(!missed)
        #expect(await aliceSharer.shares.count == before + 1)
    }

    @Test("shareRequestedSession forwards inbound sessions byte-identical")
    func forwardInbound() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let carolUser = UserId(unchecked: "@carol:x")
        let aliceSharer = FakeSharer()
        let aliceSender = FakeRoomSender()
        let bobSharer = FakeSharer()
        let alice = RoomCrypto(sharer: aliceSharer, sender: aliceSender)
        let bob = RoomCrypto(sharer: bobSharer, sender: FakeRoomSender())
        let carol = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender())
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        let shares = await aliceSharer.shares
        let sessionId = try #require(shares.first?.content["session_id"]?.stringValue)
        let originalKey = try #require(shares.first?.content["session_key"]?.stringValue)
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: try #require(shares.first).content))
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("forwarded"))
        let sent = await aliceSender.sent
        let wire = MessageEvent(
            type: sent[0].type,
            eventId: EventId(unchecked: "$fwd"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent[0].content)
        // Bob forwards the inbound session to Carol as
        // `m.forwarded_room_key` with the originator's bytes intact, so
        // the signature still verifies for third-party clients.
        let forwarded = try await bob.shareRequestedSession(
            roomId: room, sessionId: sessionId, to: carolUser,
            devices: [DeviceId("CAROL")])
        #expect(forwarded)
        let bobShares = await bobSharer.shares
        #expect(bobShares.count == 1)
        #expect(bobShares.first?.eventType == "m.forwarded_room_key")
        #expect(bobShares.first?.content["session_id"]?.stringValue == sessionId)
        #expect(bobShares.first?.content["session_key"]?.stringValue == originalKey)
        #expect(
            bobShares.first?.content["forwarding_curve25519_key_chain"]?.arrayValue
                == [])
        _ = await carol.claimUnknownSession(roomId: room, sessionId: sessionId)
        await carol.receiveRoomKey(BasicEvent(
            type: try #require(bobShares.first).eventType, sender: bobUser,
            content: try #require(bobShares.first).content))
        let decrypted = await carol.decryptRoomEvent(wire, in: room)
        #expect(decrypted?.type == "m.room.message")
        #expect(decrypted?.content["body"] == .string("forwarded"))
    }

    @Test("shareRequestedSession answers own sessions from the first-send state")
    func serveInitialSigned() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let aliceSharer = FakeSharer()
        let aliceSender = FakeRoomSender()
        let alice = RoomCrypto(sharer: aliceSharer, sender: aliceSender)
        let bob = RoomCrypto(
            sharer: FakeSharer(), sender: FakeRoomSender())
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        // Three sends move the outbound ratchet to index 3; the first
        // wire still needs the index-0 state.
        for body in ["zero", "one", "two"] {
            _ = try await alice.sendEncryptedContent(room, MessageContent.markdown(body))
        }
        let sessionId = try #require(await alice.outboundSessionId(for: room))
        let sent = await aliceSender.sent
        let served = try await alice.shareRequestedSession(
            roomId: room, sessionId: sessionId, to: bobUser,
            devices: [DeviceId("BOB")])
        #expect(served)
        let answer = try #require(await aliceSharer.shares.last)
        // Own sessions go out signed as `m.room_key`, at the
        // first-send position — not the current ratchet.
        #expect(answer.eventType == "m.room_key")
        await bob.receiveRoomKey(BasicEvent(
            type: answer.eventType, sender: aliceUser, content: answer.content))
        let wire = MessageEvent(
            type: sent[0].type, eventId: EventId(unchecked: "$e0"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent[0].content)
        let decrypted = await bob.decryptRoomEvent(wire, in: room)
        #expect(decrypted?.type == "m.room.message")
        #expect(decrypted?.content["body"] == .string("zero"))
    }

    @Test("parser carries the signed OTK count")
    func parserKeyCount() async throws {
        let response = SyncResponse(
            nextBatch: "s1",
            deviceOneTimeKeysCount: ["signed_curve25519": 7])
        #expect(SyncResponseParser.parse(response).signedKeyCount == 7)
        let empty = SyncResponseParser.parse(SyncResponse(nextBatch: "s2"))
        #expect(empty.signedKeyCount == nil)
    }

    @Test("crypto hooks forward the signed OTK count")
    func keyCountHook() async throws {
        let box = CountBox()
        let hooks = SyncCryptoHooks(handleKeyCounts: { box.record($0) })
        let delta = SyncDelta(
            nextBatch: BatchToken("s"), signedKeyCount: 3)
        _ = await applySyncCryptoHooks(hooks, to: delta)
        #expect(box.values == [3])
        _ = await applySyncCryptoHooks(
            hooks, to: SyncDelta(nextBatch: BatchToken("s")))
        #expect(box.values == [3, nil])
    }

    @Test("parser fills device lists")
    func parserDeviceLists() async throws {
        let (_, aliceUser, bobUser) = try roomFixture()
        let response = SyncResponse(
            nextBatch: "s1",
            deviceLists: DeviceLists(
                changed: [aliceUser], left: [bobUser]))
        let delta = SyncResponseParser.parse(response)
        #expect(delta.deviceChanged == [aliceUser])
        #expect(delta.deviceLeft == [bobUser])
        let empty = SyncResponseParser.parse(SyncResponse(nextBatch: "s2"))
        #expect(empty.deviceChanged.isEmpty)
        #expect(empty.deviceLeft.isEmpty)
    }

    @Test("invalidateDevices drops the device cache")
    func invalidateDevices() async throws {
        let (_, aliceUser, bobUser) = try roomFixture()
        let keys = FakeKeys()
        let alice = OlmConnector(keys: keys, sender: FakeSender())
        let bob = OlmConnector(keys: keys, sender: FakeSender())
        try await alice.configure(
            identity: DeviceIdentityKeys.generate(),
            userId: aliceUser, deviceId: DeviceId("ALICE"))
        try await bob.configure(
            identity: DeviceIdentityKeys.generate(),
            userId: bobUser, deviceId: DeviceId("BOB"))
        try await bob.ensureKeys()
        let before = await keys.queryCalls
        #expect(try await alice.deviceIds(for: bobUser) == ["BOB"])
        #expect(await keys.queryCalls == before + 1)
        // Cached: no new query.
        #expect(try await alice.deviceIds(for: bobUser) == ["BOB"])
        #expect(await keys.queryCalls == before + 1)
        await alice.invalidateDevices(for: bobUser)
        #expect(try await alice.deviceIds(for: bobUser) == ["BOB"])
        #expect(await keys.queryCalls == before + 2)
    }
}

extension FakeSharer {
    func setDevices(_ devices: [String: [String]]) {
        self.devices = devices
    }
}

/// Synchronous `@Sendable` box for `@Sendable` handler assertions.
final class SeenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [RoomCrypto.UnknownSession] = []

    func append(_ item: RoomCrypto.UnknownSession) {
        lock.withLock { items.append(item) }
    }

    var count: Int { lock.withLock { items.count } }
    var first: RoomCrypto.UnknownSession? { lock.withLock { items.first } }
}

/// Synchronous `@Sendable` box for key-count hook assertions.
final class CountBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int?] = []

    func record(_ value: Int?) {
        lock.withLock { items.append(value) }
    }

    var values: [Int?] { lock.withLock { items } }
}

@Suite("TimelinePaging")
struct TimelinePagingTests {
    private func message(_ body: String) -> MessageEvent {
        MessageEvent(
            type: "m.room.message",
            eventId: EventId(unchecked: "$\(body)"),
            sender: UserId(unchecked: "@alice:x"),
            originServerTs: 1,
            content: ["body": .string(body)])
    }

    private func reaction() -> MessageEvent {
        MessageEvent(
            type: "m.reaction",
            eventId: EventId(unchecked: "$reaction:x"),
            sender: UserId(unchecked: "@alice:x"),
            originServerTs: 1,
            content: ["m.relates_to": .object([
                "event_id": .string("$target:x"),
                "rel_type": .string("m.annotation"),
                "key": .string("👍"),
            ])])
    }

    @Test("reactionEvent finds own reaction for toggling")
    func reactionLookup() async throws {
        let target = EventId(unchecked: "$target:x")
        let events = [reaction()]
        #expect(events.reactionEvent(
            target: target, key: "👍",
            sender: UserId(unchecked: "@alice:x"))?.value == "$reaction:x")
        #expect(events.reactionEvent(
            target: target, key: "👎",
            sender: UserId(unchecked: "@alice:x")) == nil)
        #expect(events.reactionEvent(
            target: target, key: "👍",
            sender: UserId(unchecked: "@bob:x")) == nil)
    }

    @Test("reactionEvent skips redacted reactions")
    func reactionLookupSkipsRedacted() async throws {
        let target = EventId(unchecked: "$target:x")
        var stamped = reaction()
        stamped.unsigned = ["redacted_because": .object([
            "event_id": .string("$redaction:x"),
        ])]
        #expect([stamped].reactionEvent(
            target: target, key: "👍",
            sender: UserId(unchecked: "@alice:x")) == nil)
    }

#if canImport(SwiftData)
    @Test("Stored ciphertext decrypts through replaceEvent")
    func storedCiphertextRoundTrip() async throws {
        let (room, aliceUser, bobUser) = try roomFixture()
        let (alice, bob, aliceSharer, aliceSender) = try wirePair()
        await aliceSharer.setDevices([bobUser.value: ["BOB"]])
        try await alice.shareRoomKey(roomId: room, users: [bobUser])
        _ = try await alice.sendEncryptedContent(room, MessageContent.markdown("late key"))
        let sent = await aliceSender.sent
        let wire = MessageEvent(
            type: sent[0].type, eventId: EventId(unchecked: "$late"),
            sender: aliceUser, roomId: room, originServerTs: 1,
            content: sent[0].content)
        let container = try MatrixStore.makeInMemory()
        let writer = MatrixStoreWriter(modelContainer: container)
        try await writer.apply(joinedTimelineDelta([wire], roomId: room.value))
        #expect(
            try await writer.encryptedEvents(roomId: room).map(\.eventId.value)
                == ["$late"])
        // The key arrives late (backup restore, room-key share): decrypt
        // the stored row and write the plaintext back.
        let shares = await aliceSharer.shares
        await bob.receiveRoomKey(BasicEvent(
            type: "m.room_key", sender: aliceUser,
            content: shares[0].content))
        guard let decrypted = await bob.decryptRoomEvent(wire, in: room) else {
            Issue.record("stored ciphertext did not decrypt after key arrival")
            return
        }
        try await writer.replaceEvent(decrypted, roomId: room)
        #expect(try await writer.encryptedEvents(roomId: room).isEmpty)
        let stored = try await writer.storedEvents(roomId: room)
        #expect(stored.first?.messageContent?.body == "late key")
    }
#endif
}

@Suite("MatrixClientEncryption")
struct MatrixClientEncryptionTests {
    @Test("restore + configureEncryption wires hooks without network")
    @MainActor
    func smoke() async throws {
        // Against the harness: well-known adoption + /versions resolve
        // over loopback in milliseconds. Pointing restore at a dead host
        // burns two 30s connect timeouts (the 60s this suite used to take).
        try await withHarness { harness in
            let baseURL = await harness.baseURL
            let client = await MatrixClient.restore(
                homeserver: baseURL,
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"),
                accessToken: "harness-token-alice")
            #expect(client.isAuthenticated)
            #expect(client.serverVersions?.supportsVersion(.v1_13) == true)
            await client.configureEncryption()
            try? await client.transport.shutdown()
        }
    }

    @Test("decryption failure diagnostics are exposed by MatrixClient")
    @MainActor
    func failureDiagnosticsFacade() async throws {
        try await withHarness { harness in
            let client = await MatrixClient.restore(
                homeserver: await harness.baseURL,
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"),
                accessToken: "harness-token-alice")
            let room = RoomId(unchecked: "!room:test")
            let event = MessageEvent(
                type: "m.room.encrypted", eventId: EventId(unchecked: "$diagnostic"),
                sender: UserId(unchecked: "@bob:test"), roomId: room,
                originServerTs: 1,
                content: ["session_id": .string("missing-ciphertext")])

            #expect(await client.roomCrypto.decryptRoomEvent(event, in: room) == nil)
            let failure = await client.decryptionFailure(
                roomId: room, eventId: event.eventId)
            #expect(failure?.reason == .malformedEnvelope)
            #expect(failure?.sessionId == "missing-ciphertext")
            try? await client.transport.shutdown()
        }
    }

    @Test("message + device-list models round trip")
    func models() throws {
        let content = MessageContent.text("hi")
        let data = try JSONEncoder().encode(content)
        #expect(try JSONDecoder().decode(MessageContent.self, from: data) == content)
        let lists = DeviceLists(
            changed: [UserId(unchecked: "@a:x")], left: nil)
        let listsData = try JSONEncoder().encode(lists)
        #expect(
            try JSONDecoder().decode(DeviceLists.self, from: listsData)
                == lists)
    }
}
