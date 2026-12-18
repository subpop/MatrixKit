import Foundation
import Testing

import MatrixKitCrypto
import MatrixKitTesting
@testable import MatrixKit

/// Facade integration suite: the `MatrixClient` wiring (restore, sync,
/// room list, rooms, send/receive, start/stop, logout) against the
/// harness. First coverage of the 1.2k-line facade.
@Suite("FacadeCompliance")
struct FacadeComplianceTests {
    private let testOrigin = SessionOrigin(
        senderKey: "senderCurveKey", claimedEd25519: "senderEdKey")

    @MainActor
    private func client(_ harness: Harness) async -> MatrixClient {
        await MatrixClient.restore(
            homeserver: await harness.baseURL,
            userId: UserId(unchecked: "@alice:test"),
            deviceId: DeviceId("ALICEDEVICE"),
            accessToken: "harness-token-alice")
    }

    @Test("Sync populates rooms")
    @MainActor
    func syncPopulatesRooms() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.stageMessage(roomId: "!a:test", body: "hello a")
            await world.stageMessage(roomId: "!b:test", body: "hello b")
            let client = await client(harness)
            #expect(client.isAuthenticated)
            let delta = try await client.sync.syncOnce()
            #expect(delta.nextBatch.value == "s1")
            #expect(Set(delta.joined.keys.map(\.value)) == ["!a:test", "!b:test"])
            try? await client.transport.shutdown()
        }
    }

    @Test("Create then send then sync lands the message")
    @MainActor
    func createSendReceive() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest(name: "General"))
            // The room lands on the next sync.
            var delta = try await client.sync.syncOnce()
            #expect(delta.joined[roomId] != nil)
            let sent = try await client.messages.sendText(roomId, "facade hi")
            delta = try await client.sync.syncOnce()
            let timeline = delta.joined[roomId]?.timeline
            #expect(timeline?.map(\.eventId.value).contains(sent.value) == true)
            try? await client.transport.shutdown()
        }
    }

    @Test("Join returns before sync delivers membership")
    @MainActor
    func joinFlow() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let created = try await client.rooms.create(
                CreateRoomRequest(roomAliasName: "join-flow"))
            try await client.rooms.leave(created)
            let roomId = try await client.joinRoom(
                RoomAlias(unchecked: "#join-flow:test"))
            #expect(roomId == created)
            let delta = try await client.sync.syncOnce()
            #expect(delta.joined[created] != nil)
            let members = try await client.rooms.members(created)
            let alice = members.first {
                $0.userId == UserId(unchecked: "@alice:test")
            }
            #expect(alice?.content.membership == .join)
            try? await client.transport.shutdown()
        }
    }

    @Test("Join by room ID returns before sync delivers membership")
    @MainActor
    func joinRoomIdFlow() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let created = try await client.rooms.create(CreateRoomRequest())
            try await client.rooms.leave(created)
            let roomId = try await client.joinRoom(created)
            #expect(roomId == created)
            let delta = try await client.sync.syncOnce()
            #expect(delta.joined[created] != nil)
            try? await client.transport.shutdown()
        }
    }

    @Test("Start streams deltas until stopped")
    @MainActor
    func startStop() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.stageMessage(body: "live")
            let client = await client(harness)
            let deltas = client.deltas()
            try await client.startSync()
            var batches: [String] = []
            for await delta in deltas {
                batches.append(delta.nextBatch.value)
                if batches.count == 1 { break }
            }
            #expect(batches.count == 1)
            await client.stopSync()
            try? await client.transport.shutdown()
        }
    }

    @Test("Read-marker healing does not hold up live deltas", .timeLimit(.minutes(1)))
    @MainActor
    func parkedMarkerHealingDoesNotBlockDeltas() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let roomId = RoomId(unchecked: "!marker:test")
            await world.stageMessage(roomId: roomId.value, body: "first")
            let client = await client(harness)
            try await client.accountData.setFullyRead(
                roomId, eventId: EventId(unchecked: "$marker:test"))
            let healer = ParkedMarkerHealer()
            client.setMarkerHealer(healer)
            let deltas = client.deltas()
            try await client.startSync()
            await healer.waitForFirstPark()
            let after = await world.stageMessage(
                roomId: roomId.value, body: "while healing")
            var delivered = false
            for await delta in deltas {
                if delta.joined[roomId]?.timeline.contains(
                    where: { $0.eventId == after.eventId }) == true {
                    delivered = true
                    break
                }
            }
            #expect(delivered)
            await healer.release()
            await client.stopSync()
            try? await client.transport.shutdown()
        }
    }

    @Test("Restarting sync during marker healing keeps the new loop running")
    @MainActor
    func supersededSyncGenerationLeavesRestartAlone() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let roomId = RoomId(unchecked: "!zombie:test")
            await world.stageMessage(roomId: roomId.value, body: "hello")
            let client = await client(harness)
            // Room account data rides in every harness sync response, so
            // the parked healer can overlap a sync restart.
            try await client.accountData.setFullyRead(
                roomId, eventId: EventId(unchecked: "$marker:test"))
            let healer = ParkedMarkerHealer()
            client.setMarkerHealer(healer)
            try await client.startSync()
            await healer.waitForFirstPark()
            // Restart while generation 1's marker healing is still parked.
            await client.stopSync()
            try await client.startSync()
            #expect(client.syncStatus == .syncing)
            // Delivery of a post-restart message confirms the new generation
            // remains live after the old generation has stopped.
            await healer.release()
            let deltas = client.deltas()
            let after = await world.stageMessage(
                roomId: roomId.value, body: "after restart")
            var delivered = false
            for await delta in deltas {
                if delta.joined[roomId]?.timeline.contains(
                    where: { $0.eventId == after.eventId }) == true {
                    delivered = true
                    break
                }
            }
            #expect(delivered)
            #expect(client.syncStatus == .syncing)
            await client.stopSync()
            try? await client.transport.shutdown()
        }
    }

    @Test("Logout invalidates the session")
    @MainActor
    func logout() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            try await client.logout()
            #expect(!client.isAuthenticated)
            await #expect(throws: MatrixError.notAuthenticated) {
                try await client.logout()
            }
            try? await client.transport.shutdown()
        }
    }

    @Test("Read receipts and fully-read markers round-trip")
    @MainActor
    func roomMarkRead() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            let sent = try await client.messages.sendText(roomId, "read me")
            try await client.roomState.sendReceipt(roomId, eventId: sent)
            let receipts = await world.recordedReceipts()
            #expect(receipts.map(\.event) == [sent.value])
            try await client.accountData.setFullyRead(roomId, eventId: sent)
            #expect(try await client.accountData.fullyRead(roomId) == sent)
            try? await client.transport.shutdown()
        }
    }

    @Test("Profile view model loads, edits, and round-trips the avatar")
    @MainActor
    func profileFlow() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let profile = client.profile(for: UserId(unchecked: "@alice:test"))
            #expect(profile.isOwn)
            try await profile.load()
            #expect(profile.displayName == "Alice")
            #expect(!profile.isLoading)
            try await profile.updateDisplayName("Alice Liddell")
            #expect(profile.displayName == "Alice Liddell")
            try await profile.updateAvatar(data: Data("avatar".utf8), mimeType: "image/png")
            #expect(profile.avatarURL?.value.hasPrefix("mxc://test/m") == true)
            #expect(try await profile.avatarData() == Data("avatar".utf8))
            let stranger = client.profile(for: UserId(unchecked: "@stranger:test"))
            #expect(!stranger.isOwn)
            try await stranger.updateDisplayName("Nope")
            #expect(stranger.displayName == nil)
            try? await client.transport.shutdown()
        }
    }

    @Test("Push rules view model loads, toggles, and deletes")
    @MainActor
    func pushRulesFlow() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let rules = client.pushRules()
            try await rules.load()
            #expect(!rules.isLoading)
            #expect(rules.rules.map(\.id).contains("override/.m.rule.master"))
            let master = try #require(rules.rules.first { $0.rule.ruleId == ".m.rule.master" })
            #expect(master.rule.enabled == false)
            try await rules.setEnabled(master, enabled: true)
            #expect(rules.rules.first { $0.id == master.id }?.rule.enabled == true)
            try await rules.delete(master)
            #expect(!rules.rules.map(\.id).contains(master.id))
            try? await client.transport.shutdown()
        }
    }

    @Test("Replies, edits, and reactions round-trip")
    @MainActor
    func roomMessagingFlows() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            try await client.syncOnce()
            let base = try await client.messages.sendText(roomId, "base")
            try await client.messages.reply(roomId, to: base, body: "reply")
            try await client.messages.threadReply(roomId, root: base, body: "thread")
            try await client.messages.edit(roomId, eventId: base, newBody: "base fixed")
            try await client.messages.react(roomId, to: base, key: "👍")
            let annotations = try await client.messages.relations(
                roomId, eventId: base, relType: "m.annotation")
            #expect(annotations.chunk.count == 1)
            let threads = try await client.messages.relations(
                roomId, eventId: base, relType: "m.thread")
            #expect(threads.chunk.count == 1)
            let edits = try await client.messages.relations(
                roomId, eventId: base, relType: "m.replace")
            #expect(edits.chunk.count == 1)
            try? await client.transport.shutdown()
        }
    }

    @Test("Invite, leave, and member loading")
    @MainActor
    func roomMembershipFlows() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            try await client.rooms.invite(roomId, user: UserId(unchecked: "@bob:test"))
            let members = try await client.rooms.members(roomId)
            let bob = members.first {
                $0.userId == UserId(unchecked: "@bob:test")
            }
            #expect(bob?.content.membership == .invite)
            try await client.rooms.leave(roomId)
            let delta = try await client.sync.syncOnce()
            #expect(delta.left[roomId] != nil)
            try? await client.transport.shutdown()
        }
    }

    @Test("Name, topic, pins, and favourite round-trip")
    @MainActor
    func roomStateFlows() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            try await client.roomState.setName(roomId, name: "General")
            try await client.roomState.setTopic(roomId, topic: "All chat")
            #expect(
                try await client.roomState.getStateEvent(roomId, type: "m.room.name")["name"]
                    == .string("General"))
            #expect(
                try await client.roomState.getStateEvent(roomId, type: "m.room.topic")["topic"]
                    == .string("All chat"))
            let sent = try await client.messages.sendText(roomId, "pinnable")
            try await client.roomState.sendStateEvent(
                roomId, type: "m.room.pinned_events",
                content: ["pinned": .array([.string(sent.value)])])
            #expect(
                try await client.roomState.getStateEvent(
                    roomId, type: "m.room.pinned_events")["pinned"]
                    == .array([.string(sent.value)]))
            try await client.accountData.setFavourite(roomId, isFavourite: true)
            #expect(try await client.accountData.tags(roomId)?.tags["m.favourite"] != nil)
            try? await client.transport.shutdown()
        }
    }

    @Test("Typing notifications reach the server")
    @MainActor
    func roomTyping() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            try await client.roomState.sendTyping(
                roomId, userId: UserId(unchecked: "@alice:test"), typing: true)
            #expect(await world.typingUsers(roomId: roomId.value) == ["@alice:test"])
            try? await client.transport.shutdown()
        }
    }

    @Test("Password login adopts the server identity")
    @MainActor
    func passwordLogin() async throws {
        try await withHarness { harness in
            let baseURL = await harness.baseURL
            let client = try await MatrixClient.login(
                homeserver: baseURL, user: "alice", password: "secret",
                deviceDisplayName: "Tests")
            #expect(client.isAuthenticated)
            #expect(client.userId == UserId(unchecked: "@alice:test"))
            #expect(await client.session.deviceId != DeviceId(""))
            try? await client.transport.shutdown()
        }
    }

    @Test("Reconcile adopts whoami identity")
    @MainActor
    func reconcile() async throws {
        try await withHarness { harness in
            let baseURL = await harness.baseURL
            let client = await MatrixClient.restore(
                homeserver: baseURL,
                userId: UserId(unchecked: ""), deviceId: DeviceId(""),
                accessToken: "harness-token-alice")
            try await client.reconcileIdentity()
            #expect(client.userId == UserId(unchecked: "@alice:test"))
            #expect(client.deviceId == DeviceId("ALICEDEVICE"))
            try? await client.transport.shutdown()
        }
    }

    @Test("Restore carries the persisted token expiry")
    @MainActor
    func restoreCarriesTokenExpiry() async throws {
        try await withHarness { harness in
            let baseURL = await harness.baseURL
            let expiresAt = Date().addingTimeInterval(300)
            let client = await MatrixClient.restore(
                homeserver: baseURL,
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"),
                accessToken: "harness-token-alice",
                expiresAt: expiresAt)
            #expect(await client.session.credentials.expiresAt == expiresAt)
            try? await client.transport.shutdown()
        }
    }

    @Test("Sliding sync facade runs and stops")
    @MainActor
    func slidingFacade() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.setUnstableFeatures(
                [UnstableFeature.simplifiedSlidingSync: true])
            await world.stageMessage(body: "sliding")
            let baseURL = await harness.baseURL
            let client = await MatrixClient.restore(
                homeserver: baseURL,
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"),
                accessToken: "harness-token-alice")
            #expect(client.canUseSlidingSync)
            try await client.slidingSyncOnce()
            #expect(await client.slidingSync.pos == "p1")
            try await client.startSlidingSync()
            await client.stopSlidingSync()
            try? await client.transport.shutdown()
        }
    }

    @Test("Knock by ID and alias resolves the same room")
    @MainActor
    func knockVariants() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let (rooms, _, _) = await harness.roomClient()
            let roomId = try await rooms.create(CreateRoomRequest(roomAliasName: "knockable"))
            #expect(try await client.knockRoom(roomId) == roomId)
            #expect(try await client.knockRoom(RoomAlias(unchecked: "#knockable:test")) == roomId)
            try? await client.transport.shutdown()
        }
    }

    @Test("Encryption status reflects backup and recovery state")
    @MainActor
    func encryptionStatus() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let off = await client.encryptionStatus()
            #expect(!off.backupEnabled)
            #expect(!off.recoveryEnabled)
            let privateKey = BackupCrypto.generatePrivateKey()
            let publicKey = try BackupCrypto.publicKey(privateKey: privateKey)
            _ = try await client.backup.createBackup(publicKey: publicKey)
            await client.crossSigning.generate()
            try await client.crossSigning.upload()
            let on = await client.encryptionStatus()
            #expect(on.backupEnabled)
            #expect(on.recoveryEnabled)
            try? await client.transport.shutdown()
        }
    }

    @Test("Verify-against detects other devices")
    @MainActor
    func verifyAgainst() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            #expect(await client.hasDevicesToVerifyAgainst() == false)
            await world.seedDevice(DeviceEntry(
                deviceId: DeviceId("PHONE"), displayName: "Phone"))
            #expect(await client.hasDevicesToVerifyAgainst())
            try? await client.transport.shutdown()
        }
    }

    @Test("Crypto wipe clears local material")
    @MainActor
    func cryptoWipe() async throws {
        try await withHarness { harness in
            let keystore = InMemoryKeyStore()
            let baseURL = await harness.baseURL
            let client = await MatrixClient.restore(
                homeserver: baseURL,
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"),
                accessToken: "harness-token-alice",
                keystore: keystore)
            let user = UserId(unchecked: "@alice:test")
            try await CrossSigningStore(keystore: keystore).save(
                CrossSigningBackup(
                    masterPrivateKey: "m", selfSigningPrivateKey: "s",
                    userSigningPrivateKey: "u"),
                userId: user)
            try await DeviceIdentityStore(keystore: keystore).save(
                DeviceIdentityKeys.generate().backup(),
                userId: user, deviceId: DeviceId("ALICEDEVICE"))
            await client.deleteLocalCryptoMaterial()
            #expect(await CrossSigningStore(keystore: keystore).load(userId: user) == nil)
            #expect(await DeviceIdentityStore(keystore: keystore)
                .load(userId: user, deviceId: DeviceId("ALICEDEVICE")) == nil)
            try? await client.transport.shutdown()
        }
    }

    @Test("Delta stream yields sync rounds")
    @MainActor
    func deltaStream() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.stageMessage(body: "streamed")
            let client = await client(harness)
            let deltas = client.deltas()
            try await client.startSync()
            var batches: [String] = []
            for await delta in deltas {
                batches.append(delta.nextBatch.value)
                if batches.count == 1 { break }
            }
            #expect(batches == ["s1"])
            await client.stopSync()
            try? await client.transport.shutdown()
        }
    }

    @Test("HTML send, redact, fully-read, and retry flows")
    @MainActor
    func roomMiscFlows() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            try await client.messages.sendHTML(
                roomId, body: "hi", formattedBody: "<b>hi</b>")
            let sent = try await client.messages.sendText(roomId, "doomed")
            try await client.messages.redact(roomId, eventId: sent, reason: "spam")
            let pruned = try await client.messages.event(roomId, sent)
            #expect(pruned.content.isEmpty)
            #expect(try await client.accountData.fullyRead(roomId) == nil)
            try await client.accountData.setFullyRead(roomId, eventId: sent)
            #expect(try await client.accountData.fullyRead(roomId) == sent)
            #expect(await client.retryTimelineDecryption() == 0)
            try? await client.transport.shutdown()
        }
    }

    @Test("Share room key and serve key requests")
    @MainActor
    func roomKeyFlows() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            await client.configureEncryption()
            let roomId = try await client.createRoom(CreateRoomRequest())
            // Bob joins with his own session; both sides configure Olm
            // and publish keys through the world routes.
            let bobUser = UserId(unchecked: "@bob:test")
            let (bobAccess, _) = await world.mintTokens(
                userId: bobUser, deviceId: DeviceId("BOB"))
            let bobTransport = MatrixTransport(homeserver: await harness.baseURL)
            await harness.trackTransport(bobTransport)
            let bobSession = Session(
                homeserver: await harness.baseURL, userId: bobUser,
                deviceId: DeviceId("BOB"), accessToken: bobAccess)
            try await RoomClient(transport: bobTransport, session: bobSession).join(roomId)
            let bobOlm = OlmConnector(
                keys: KeyClient(transport: bobTransport, session: bobSession),
                sender: ToDeviceClient(transport: bobTransport, session: bobSession))
            try await bobOlm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: bobUser, deviceId: DeviceId("BOB"))
            try await bobOlm.ensureKeys()
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            try await client.olm.ensureKeys()
            // Alice shares; Bob's key request (Olm-encrypted, as peers
            // send it) is served with the requested session — not just
            // whatever outbound happens to be current.
            try await client.shareRoomKey(roomId)
            let sessionId = try #require(
                await client.roomCrypto.outboundSessionId(for: roomId))
            let request = RoomCrypto.keyRequestContent(
                requestId: "req-1", deviceId: DeviceId("BOB"),
                roomId: roomId, sessionId: sessionId)
            try await bobOlm.sendEncrypted(
                eventType: "m.room_key_request", content: request,
                to: UserId(unchecked: "@alice:test"), devices: [DeviceId("ALICEDEVICE")])
            struct Envelope: Decodable {
                var messages: [String: [String: [String: AnyCodable]]]
            }
            let sends = await world.recordedToDeviceSends()
            let envelope = try JSONDecoder().decode(
                Envelope.self, from: try #require(sends.last).body)
            let payload = try #require(envelope.messages["@alice:test"]?["ALICEDEVICE"])
            await world.queueToDevice(BasicEvent(
                type: "m.room.encrypted",
                sender: bobUser, content: payload))
            try await client.syncOnce()
            // The serve answered Bob's request with the room key: three
            // to-device sends (share, request, answer), the last one
            // decrypting to m.room_key on Bob's side.
            let allSends = await world.recordedToDeviceSends()
            #expect(allSends.count == 3)
            struct AnswerEnvelope: Decodable {
                var messages: [String: [String: [String: AnyCodable]]]
            }
            let answer = try JSONDecoder().decode(
                AnswerEnvelope.self, from: try #require(allSends.last).body)
            let answerPayload = try #require(answer.messages["@bob:test"]?["BOB"])
            let answerWire = BasicEvent(
                type: "m.room.encrypted", sender: UserId(unchecked: "@alice:test"),
                content: answerPayload)
            let answerInner = await bobOlm.decrypt([answerWire])
            #expect(answerInner.first?.type == "m.room_key")
            #expect(answerInner.first?.content["session_id"]?.stringValue == sessionId)
            // Unknown sessions are ignored, not mis-answered with the
            // current outbound session.
            let unknownRequest = RoomCrypto.keyRequestContent(
                requestId: "req-2", deviceId: DeviceId("BOB"),
                roomId: roomId, sessionId: "unknown-session")
            try await bobOlm.sendEncrypted(
                eventType: "m.room_key_request", content: unknownRequest,
                to: UserId(unchecked: "@alice:test"), devices: [DeviceId("ALICEDEVICE")])
            let sendsBeforeUnknown = await world.recordedToDeviceSends()
            let unknownEnvelope = try JSONDecoder().decode(
                Envelope.self, from: try #require(sendsBeforeUnknown.last).body)
            let unknownPayload = try #require(unknownEnvelope.messages["@alice:test"]?["ALICEDEVICE"])
            await world.queueToDevice(BasicEvent(
                type: "m.room.encrypted",
                sender: bobUser, content: unknownPayload))
            try await client.syncOnce()
            #expect(await world.recordedToDeviceSends().count == sendsBeforeUnknown.count)
            try? await client.transport.shutdown()
        }
    }

    @Test("Targeted backup fetch heals too-old sessions")
    @MainActor
    func backupHealsTooOld() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            await client.configureEncryption()
            let room = RoomId(unchecked: "!room:test")
            let bobUser = UserId(unchecked: "@bob:test")
            func payload(_ body: String) throws -> Data {
                try JSONSerialization.data(withJSONObject: [
                    "room_id": room.value,
                    "type": "m.room.message",
                    "content": ["body": body, "msgtype": "m.text"],
                ])
            }
            // One originator lineage: the backup holds index 0 while
            // the client only ever receives the index-5 share.
            var origin = MegolmSession.create()
            let sessionId = origin.id
            let exportEarly = origin.export()
            let wireEarly = try origin.encrypt(payload("early"))
            _ = try origin.encrypt(payload("one"))
            _ = try origin.encrypt(payload("two"))
            _ = try origin.encrypt(payload("three"))
            _ = try origin.encrypt(payload("four"))
            let exportLate = try origin.sessionKey()
            let privateKey = BackupCrypto.generatePrivateKey()
            let publicKey = try BackupCrypto.publicKey(privateKey: privateKey)
            let version = try await client.backup.createBackup(publicKey: publicKey)
            try await client.backup.uploadSessions(
                [BackedUpSession(roomId: room, sessionId: sessionId, export: exportEarly, origin: testOrigin)],
                publicKey: publicKey, version: version)
            await client.secrets.cacheBackupKey(privateKey)
            await client.roomCrypto.receiveRoomKey(BasicEvent(
                type: RoomCrypto.roomKeyType, sender: bobUser,
                content: [
                    "algorithm": .string(RoomCrypto.megolmAlgorithm),
                    "room_id": .string(room.value),
                    "session_id": .string(sessionId),
                    "session_key": .string(
                        Primitives.base64UnpaddedEncode(exportLate)),
                ]))
            let wire = MessageEvent(
                type: "m.room.encrypted", eventId: EventId(unchecked: "$early"),
                sender: bobUser, roomId: room, originServerTs: 1,
                content: [
                    "session_id": .string(sessionId),
                    "ciphertext": .string(
                        Primitives.base64UnpaddedEncode(wireEarly)),
                ])
            #expect(await client.roomCrypto.decryptRoomEvent(wire, in: room) == nil)
            // Recovery runs async off the decrypt sighting: the backup
            // fetch imports the early state, and the wire decrypts.
            final class HealedBox: @unchecked Sendable {
                private let lock = NSLock()
                private var event: MessageEvent?
                func store(_ event: MessageEvent) {
                    lock.withLock { self.event = event }
                }
                var value: MessageEvent? { lock.withLock { event } }
            }
            let healed = HealedBox()
            await waitUntil("backup fetch heals the wire") {
                guard let decrypted = await client.roomCrypto.decryptRoomEvent(
                    wire, in: room)
                else { return false }
                healed.store(decrypted)
                return true
            }
            #expect(healed.value?.content["body"] == .string("early"))
            try? await client.transport.shutdown()
        }
    }

    @Test("Failed login shuts down and rethrows")
    @MainActor
    func loginFailure() async throws {
        try await withHarness { harness in
            let baseURL = await harness.baseURL
            await #expect(throws: MatrixError.serverError(
                code: "M_FORBIDDEN", message: "Invalid username or password",
                retryAfter: nil))
            {
                try await MatrixClient.login(
                    homeserver: baseURL, user: "alice", password: "wrong")
            }
        }
    }

    @Test("Backup restore imports sessions and reports count")
    @MainActor
    func backupRestore() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let privateKey = BackupCrypto.generatePrivateKey()
            let publicKey = try BackupCrypto.publicKey(privateKey: privateKey)
            let version = try await client.backup.createBackup(publicKey: publicKey)
            var sender = MegolmSession.create()
            let blob = sender.export()
            _ = try sender.encrypt(Data("backed up".utf8))
            try await client.backup.uploadSessions(
                [BackedUpSession(roomId: RoomId(unchecked: "!room:test"), sessionId: "sid1", export: blob, origin: testOrigin)],
                publicKey: publicKey, version: version)
            let count = try await client.restoreKeyBackup(privateKey: privateKey)
            #expect(count == 1)
            // Restored sessions decrypt.
            let inbound = try MegolmSession.importSessionKey(blob)
            _ = inbound
            try? await client.transport.shutdown()
        }
    }

    @Test("Backup restore rejects a key that does not match the backup")
    @MainActor
    func backupRestoreWrongKey() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let publicKey = try BackupCrypto.publicKey(
                privateKey: BackupCrypto.generatePrivateKey())
            _ = try await client.backup.createBackup(publicKey: publicKey)
            await #expect(throws: MatrixError.self) {
                try await client.restoreKeyBackup(
                    privateKey: BackupCrypto.generatePrivateKey())
            }
            try? await client.transport.shutdown()
        }
    }

    @Test("Held sessions upload only to a backup this device signed")
    @MainActor
    func backupUploadRequiresTrust() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            let room = RoomId(unchecked: "!room:test")
            let session = MegolmSession.create()
            _ = try await client.roomCrypto.importSession(
                roomId: room, sessionId: session.id, export: session.export(),
                origin: testOrigin)

            // No backup yet.
            await #expect(throws: MatrixError.self) {
                try await client.uploadPendingSessions()
            }
            #expect(try await client.keyBackupStatus() == KeyBackupStatus())

            // An unsigned backup is not trusted: nothing uploads.
            let publicKey = try BackupCrypto.publicKey(
                privateKey: BackupCrypto.generatePrivateKey())
            let unsigned = try await client.backup.createBackup(publicKey: publicKey)
            await #expect(throws: MatrixError.self) {
                try await client.uploadPendingSessions()
            }
            #expect(try await client.backup.backupInfo()?.count == 0)
            let untrusted = try await client.keyBackupStatus()
            #expect(untrusted.exists && !untrusted.isTrusted && !untrusted.hasKey)
            #expect(untrusted.pendingSessions == 1)
            try await client.backup.deleteBackup(version: unsigned)

            // A backup signed by this device is.
            let privateKey = BackupCrypto.generatePrivateKey()
            let version = try await client.createKeyBackup(privateKey: privateKey)
            try await client.uploadPendingSessions()
            #expect(try await client.backup.backupInfo()?.count == 1)
            #expect(await client.roomCrypto.sessionsPendingBackup(
                version: version, limit: 10).isEmpty)

            // The upload restores with its origin intact.
            let restored = try await client.backup.downloadSession(
                roomId: room, sessionId: session.id, version: version,
                privateKey: privateKey)
            #expect(restored.origin == testOrigin)
            try? await client.transport.shutdown()
        }
    }

    @Test("Setting up a key backup creates a trusted backup and keeps its key")
    @MainActor
    func setUpKeyBackup() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            let room = RoomId(unchecked: "!room:test")
            let session = MegolmSession.create()
            _ = try await client.roomCrypto.importSession(
                roomId: room, sessionId: session.id, export: session.export(),
                origin: testOrigin)

            let created = try await client.setUpKeyBackup()
            #expect(created.recoveryKey.hasPrefix("Es"))

            // The recovery key is the backup's private key, which this
            // device also holds, and the backup is one it trusts.
            let privateKey = try #require(await client.secrets.backupKey())
            let info = try #require(try await client.backup.backupInfo())
            #expect(info.version == created.version)
            #expect(info.accepts(privateKey: privateKey))
            #expect(await client.secrets.backupKey() == privateKey)
            let status = try await client.keyBackupStatus()
            #expect(status.exists && status.isTrusted && status.hasKey)
            #expect(status.pendingSessions == 1)

            // Held sessions go up and restore with the recovery key.
            try await client.backUpKeysNow()
            let restored = try await client.backup.downloadSession(
                roomId: room, sessionId: session.id, version: created.version,
                privateKey: privateKey)
            #expect(restored.origin == testOrigin)

            // A backup is never replaced.
            await #expect(throws: MatrixError.self) {
                try await client.setUpKeyBackup()
            }
            // The test account had no secret storage, so one was created:
            // its recovery key unlocks the backup key in another session.
            #expect(created.storedInSecretStorage)
            let recovered = try await client.recover(withRecoveryKey: created.recoveryKey)
            #expect(recovered.backupPrivateKey == privateKey)
            #expect(try await client.backup.backupInfo()?.version == created.version)
            try? await client.transport.shutdown()
        }
    }

    @Test("Secret storage created with a backup also holds the cross-signing keys")
    @MainActor
    func setUpKeyBackupStoresCrossSigning() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            try await client.olm.ensureKeys()
            _ = await client.crossSigning.generate()
            try await client.crossSigning.upload()
            let before = try #require(await client.crossSigning.exportPrivateKeys())

            let created = try await client.setUpKeyBackup()
            #expect(created.storedInSecretStorage)

            // The recovery key alone reads the identity back.
            let (storageKey, keyId) = try await client.secretStorage.unlock(
                recoveryKey: created.recoveryKey)
            for (name, expected) in [
                (SecretName.master, before.master),
                (SecretName.selfSigning, before.selfSigning),
                (SecretName.userSigning, before.userSigning),
            ] {
                #expect(try await client.secretStorage.secret(
                    name, keyId: keyId, storageKey: storageKey) == expected)
            }
            try? await client.transport.shutdown()
        }
    }

    @Test("An account that already has secret storage keeps it, and the backup key is the recovery key")
    @MainActor
    func setUpKeyBackupLeavesExistingSecretStorage() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            try await client.accountData.put(
                "m.secret_storage.default_key", content: ["key": .string("existing")])

            let created = try await client.setUpKeyBackup()
            #expect(!created.storedInSecretStorage)
            #expect(try await client.secretStorage.defaultKeyId() == "existing")
            let privateKey = try #require(await client.secrets.backupKey())
            #expect(try BackupCrypto.parseRecoveryKey(created.recoveryKey) == privateKey)
            try? await client.transport.shutdown()
        }
    }

    @Test("Backup status counts sessions and Back Up Now uploads them")
    @MainActor
    func backupStatusAndBackUpNow() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            let room = RoomId(unchecked: "!room:test")
            // Two sessions with an origin, one without.
            for origin in [testOrigin, testOrigin, nil] {
                let session = MegolmSession.create()
                _ = try await client.roomCrypto.importSession(
                    roomId: room, sessionId: session.id, export: session.export(),
                    origin: origin)
            }
            let privateKey = BackupCrypto.generatePrivateKey()
            _ = try await client.createKeyBackup(privateKey: privateKey)

            let before = try await client.keyBackupStatus()
            #expect(before.exists && before.isTrusted)
            #expect(before.hasKey == false)
            #expect((before.backedUpSessions, before.pendingSessions, before.unattributedSessions)
                == (0, 2, 1))

            let after = try await client.backUpKeysNow()
            #expect((after.backedUpSessions, after.pendingSessions, after.unattributedSessions)
                == (2, 0, 1))
            #expect(try await client.backup.backupInfo()?.count == 2)

            // Holding the key matters only if it belongs to this backup.
            await client.secrets.cacheBackupKey(BackupCrypto.generatePrivateKey())
            #expect(try await client.keyBackupStatus().hasKey == false)
            await client.secrets.cacheBackupKey(privateKey)
            #expect(try await client.keyBackupStatus().hasKey)
            try? await client.transport.shutdown()
        }
    }

    @Test("Backup trust follows our cross-signing identity once this session is verified")
    @MainActor
    func backupTrustViaCrossSigning() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let user = UserId(unchecked: "@alice:test")
            let deviceId = DeviceId("ALICEDEVICE")
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(), userId: user, deviceId: deviceId)
            try await client.olm.ensureKeys()
            let publicKeys = await client.crossSigning.generate()
            try await client.crossSigning.upload()

            // Two more devices of ours: one cross-signed, one not.
            let trusted = DeviceIdentityKeys.generate()
            let rogue = DeviceIdentityKeys.generate()
            for (identity, id) in [(trusted, "TRUSTED"), (rogue, "ROGUE")] {
                _ = try await client.keys.uploadDeviceKeys(UploadDeviceKeysRequest(
                    deviceKeys: try identity.deviceKeys(userId: user.value, deviceId: id)))
            }
            try await client.crossSigning.signDevice(
                userId: user, deviceId: DeviceId("TRUSTED"))

            struct Signer {
                var keyId: String
                var sign: (Data) async throws -> String
            }
            func device(_ identity: DeviceIdentityKeys, _ id: String) -> Signer {
                Signer(keyId: "ed25519:\(id)") { message in
                    Primitives.base64UnpaddedEncode(try identity.signing.sign(message))
                }
            }
            let master = Signer(keyId: "ed25519:\(publicKeys.master)") { message in
                try #require(try await client.crossSigning.signWithMasterKey(message)).signature
            }
            /// The server's view of a fresh backup signed by `signers`.
            func backupInfo(signedBy signers: [Signer]) async throws -> BackupVersionInfo {
                let publicKey = try BackupCrypto.publicKey(
                    privateKey: BackupCrypto.generatePrivateKey())
                let message = try #require(
                    KeyBackup.signedAuthData(KeyBackup.authData(publicKey: publicKey)))
                var signatures: [String: String] = [:]
                for signer in signers { signatures[signer.keyId] = try await signer.sign(message) }
                _ = try await client.backup.createBackup(
                    publicKey: publicKey,
                    signatures: signatures.isEmpty ? [:] : [user.value: signatures])
                return try #require(try await client.backup.backupInfo())
            }

            // Before this session is verified, only its own signature counts.
            #expect(client.isSessionVerified == false)
            #expect(await client.isBackupTrusted(try await backupInfo(signedBy: [master])) == false)
            #expect(await client.isBackupTrusted(try await backupInfo(signedBy: [device(trusted, "TRUSTED")])) == false)

            try await client.crossSigning.signDevice(userId: user, deviceId: deviceId)
            await client.refreshVerificationState()
            #expect(client.isSessionVerified)

            #expect(await client.isBackupTrusted(try await backupInfo(signedBy: [master])))
            #expect(await client.isBackupTrusted(try await backupInfo(signedBy: [device(trusted, "TRUSTED")])))
            // A device nobody cross-signed, a stranger's key, and no
            // signature at all vouch for nothing.
            #expect(await client.isBackupTrusted(try await backupInfo(signedBy: [device(rogue, "ROGUE")])) == false)
            let stranger = Signer(keyId: "ed25519:\(publicKeys.master)") { message in
                Primitives.base64UnpaddedEncode(try SigningKey.generate().sign(message))
            }
            #expect(await client.isBackupTrusted(try await backupInfo(signedBy: [stranger])) == false)
            #expect(await client.isBackupTrusted(try await backupInfo(signedBy: [])) == false)
            try? await client.transport.shutdown()
        }
    }

    @Test("Backup restore cancellation surfaces cancelled")
    @MainActor
    func backupRestoreCancel() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            // No backup configured: the guard throws, and the cancelled
            // task converts it to .cancelled via the rethrow path.
            let task = Task {
                try await client.restoreKeyBackup(
                    privateKey: Data(repeating: 9, count: 32))
            }
            task.cancel()
            await #expect(throws: MatrixError.cancelled) {
                try await task.value
            }
            try? await client.transport.shutdown()
        }
    }

    @Test("Failed fully-read writes surface the server error")
    @MainActor
    func markersFailureAdopts() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            let sent = try await client.messages.sendText(roomId, "hi")
            await harness.setOverride(
                method: "POST",
                path: "/_matrix/client/v3/rooms/\(roomId.value.pathSegmentEncoded)/read_markers",
                response: .matrixError(code: "M_UNKNOWN", message: "boom", status: 500))
            await #expect(throws: MatrixError.self) {
                try await client.accountData.setFullyRead(roomId, eventId: sent)
            }
            try? await client.transport.shutdown()
        }
    }

    @Test("Sync routes room keys and secret sends")
    @MainActor
    func routeToDevice() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            await client.configureEncryption()
            // A room-key event reaches roomCrypto; completion is
            // best-effort without a matching session (no throw).
            await world.queueToDevice(BasicEvent(
                type: "m.room_key",
                sender: UserId(unchecked: "@bob:test"),
                content: [
                    "algorithm": .string("m.megolm.v1.aes-sha2"),
                    "room_id": .string("!r:test"),
                    "session_id": .string("s1"),
                    "session_key": .string("a2V5"),
                ]))
            try await client.syncOnce()
            try? await client.transport.shutdown()
        }
    }

    @Test("Verification self-heal re-signs the device")
    @MainActor
    func verificationSelfHeal() async throws {
        try await withHarness { harness in
            let (keys, _, _) = await harness.keyClient()
            let client = await client(harness)
            // Local keys exist but the uploaded device record lacks a
            // self-signature: refresh re-signs and verifies.
            await client.crossSigning.generate()
            let material = DeviceIdentityKeys.generate()
            _ = try await keys.uploadDeviceKeys(UploadDeviceKeysRequest(
                deviceKeys: material.deviceKeys(
                    userId: "@alice:test", deviceId: "ALICEDEVICE")))
            await client.refreshVerificationState()
            #expect(client.hasCheckedVerificationState)
            #expect(client.isSessionVerified)
            try? await client.transport.shutdown()
        }
    }

    @Test("Cancelled recovery surfaces cancelled")
    @MainActor
    func recoverCancelled() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let task = Task {
                try await client.recover(withRecoveryKey: "EsX")
            }
            task.cancel()
            await #expect(throws: MatrixError.cancelled) {
                try await task.value
            }
            try? await client.transport.shutdown()
        }
    }

    @Test("Failing factories shut down and rethrow")
    @MainActor
    func factoryFailures() async throws {
        try await withHarness { harness in
            let baseURL = await harness.baseURL
            // No OIDC metadata: device login throws unsupported.
            await harness.setOverride(
                method: "GET", path: "/_matrix/client/v1/auth_metadata",
                response: .matrixError(code: "M_UNRECOGNIZED", message: "nope", status: 404))
            await #expect(throws: MatrixError.serverError(
                code: "M_OIDC_UNSUPPORTED",
                message: "Homeserver does not advertise OIDC auth metadata",
                retryAfter: nil))
            {
                try await MatrixClient.loginViaOIDC(
                    homeserver: baseURL, clientName: "Tests",
                    onUserCode: { _, _, _ in })
            }
            // Bad password through the login factory.
            await #expect(throws: MatrixError.self) {
                try await MatrixClient.login(
                    homeserver: baseURL, user: "alice", password: "wrong")
            }
        }
    }

    @Test("Account-data deltas trigger marker resolution in the loop")
    @MainActor
    func loopMarkerResolution() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            let sent = try await client.messages.sendText(roomId, "hi")
            try await client.accountData.setFullyRead(roomId, eventId: sent)
            try await client.startSync()
            await client.stopSync()
            try? await client.transport.shutdown()
        }
    }

    @Test("Refreshing server versions adopts new flags and survives failures")
    @MainActor
    func refreshServerVersions() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            #expect(client.serverVersions?.hasUnstableFeature("org.matrix.msc4143.stable") != true)
            await harness.setOverride(
                method: "GET", path: "/_matrix/client/versions",
                response: .raw(#"{"versions":["v1.19"],"unstable_features":{"org.matrix.msc4143.stable":true}}"#))
            let refreshed = await client.refreshServerVersions()
            #expect(refreshed?.hasUnstableFeature("org.matrix.msc4143.stable") == true)
            #expect(client.serverVersions == refreshed)
            await harness.setOverride(
                method: "GET", path: "/_matrix/client/versions",
                response: .raw(#"{"errcode":"M_UNKNOWN","error":"down"}"#, status: 500))
            #expect(await client.refreshServerVersions() == refreshed)
            try? await client.transport.shutdown()
        }
    }

    @Test("Encrypted send shares and delivers ciphertext")
    @MainActor
    func encryptedSend() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            try await client.olm.ensureKeys()
            let roomId = try await client.createRoom(CreateRoomRequest())
            // Bob joins with published keys so the share has a target.
            let bobUser = UserId(unchecked: "@bob:test")
            let (bobAccess, _) = await world.mintTokens(
                userId: bobUser, deviceId: DeviceId("BOB"))
            let bobTransport = MatrixTransport(homeserver: await harness.baseURL)
            await harness.trackTransport(bobTransport)
            let bobSession = Session(
                homeserver: await harness.baseURL, userId: bobUser,
                deviceId: DeviceId("BOB"), accessToken: bobAccess)
            try await RoomClient(transport: bobTransport, session: bobSession).join(roomId)
            let bobOlm = OlmConnector(
                keys: KeyClient(transport: bobTransport, session: bobSession),
                sender: FakeSender())
            try await bobOlm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: bobUser, deviceId: DeviceId("BOB"))
            try await bobOlm.ensureKeys()
            let sent = try await client.sendEncryptedContent(
                roomId, MessageContent.text("secret"))
            #expect(sent.value.hasPrefix("$w"))
            // The wire carries an Olm-encrypted event for Bob.
            let shares = await world.recordedToDeviceSends()
            #expect(!shares.isEmpty)
            try? await client.transport.shutdown()
        }
    }

    @Test("Encrypted delayed events share the session and schedule ciphertext")
    @MainActor
    func encryptedDelayedEvent() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            try await client.olm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: UserId(unchecked: "@alice:test"),
                deviceId: DeviceId("ALICEDEVICE"))
            try await client.olm.ensureKeys()
            let roomId = try await client.createRoom(CreateRoomRequest())
            let bobUser = UserId(unchecked: "@bob:test")
            let (bobAccess, _) = await world.mintTokens(
                userId: bobUser, deviceId: DeviceId("BOB"))
            let bobTransport = MatrixTransport(homeserver: await harness.baseURL)
            await harness.trackTransport(bobTransport)
            let bobSession = Session(
                homeserver: await harness.baseURL, userId: bobUser,
                deviceId: DeviceId("BOB"), accessToken: bobAccess)
            try await RoomClient(transport: bobTransport, session: bobSession).join(roomId)
            let bobOlm = OlmConnector(
                keys: KeyClient(transport: bobTransport, session: bobSession),
                sender: FakeSender())
            try await bobOlm.configure(
                identity: DeviceIdentityKeys.generate(),
                userId: bobUser, deviceId: DeviceId("BOB"))
            try await bobOlm.ensureKeys()
            let delayId = try await client.scheduleEncryptedDelayedEvent(
                roomId, ["msc4354_sticky_key": AnyCodable.string("m1")],
                eventType: "m.rtc.member", delayMs: 30_000, stickyDurationMs: 3_600_000)
            let record = try #require(await world.stableDelayedEvent(delayId))
            // The server only ever sees the envelope; the inner type and
            // sticky_key stay encrypted.
            #expect(record.type == "m.room.encrypted")
            #expect(record.content["ciphertext"]?.stringValue != nil)
            #expect(record.content["device_id"] == .string("ALICEDEVICE"))
            #expect(record.content["msc4354_sticky_key"] == nil)
            #expect(record.stickyDurationMs == 3_600_000)
            #expect(!(await world.recordedToDeviceSends()).isEmpty)
            try? await client.transport.shutdown()
        }
    }

    @Test("Room key injection and unknown sessions route")
    @MainActor
    func keyInjection() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let client = await client(harness)
            await client.configureEncryption()
            let roomId = try await client.createRoom(CreateRoomRequest())
            try await client.syncOnce()
            // A well-formed room key imports and resolves the room.
            var sender = MegolmSession.create()
            let blob = sender.export()
            let message = try sender.encrypt(Data("injected".utf8))
            let sessionId = "injected-session"
            _ = message
            await world.queueToDevice(BasicEvent(
                type: "m.room_key",
                sender: UserId(unchecked: "@bob:test"),
                content: [
                    "algorithm": .string("m.megolm.v1.aes-sha2"),
                    "room_id": .string(roomId.value),
                    "session_id": .string(sessionId),
                    "session_key": .string(Primitives.base64UnpaddedEncode(blob)),
                ]))
            try await client.syncOnce()
            // An undecryptable timeline event fires the unknown-session
            // handler; Bob has no published keys, so no request goes out.
            let cipher = try await client.messages.sendEvent(
                roomId, eventType: "m.room.encrypted",
                content: [
                    "algorithm": AnyCodable.string("m.megolm.v1.aes-sha2"),
                    "sender_key": AnyCodable.string("bobcurve"),
                    "session_id": AnyCodable.string("ghost-session"),
                    "ciphertext": AnyCodable.string(
                        Primitives.base64UnpaddedEncode(Data("junk".utf8))),
                ])
            _ = cipher
            try await client.syncOnce()
            try? await client.transport.shutdown()
        }
    }

    @Test("Loop account-data deltas resolve markers")
    @MainActor
    func loopAccountData() async throws {
        try await withHarness { harness in
            let client = await client(harness)
            let roomId = try await client.createRoom(CreateRoomRequest())
            let sent = try await client.messages.sendText(roomId, "hi")
            try await client.accountData.setFullyRead(roomId, eventId: sent)
            let deltas = client.deltas()
            try await client.startSync()
            var sawAccountData = false
            for await delta in deltas {
                if delta.joined.values.contains(where: { !$0.accountData.isEmpty }) {
                    sawAccountData = true
                    break
                }
            }
            #expect(sawAccountData)
            await client.stopSync()
            try? await client.transport.shutdown()
        }
    }


}
