import Foundation
import Testing

import MatrixKitTesting
@testable import MatrixKit

/// Sync compliance suite — the Wave 2 reference pattern: SDK sync engine
/// against world state, asserting wire behavior, cursor handling, and
/// crypto-hook delivery. State application is covered by the writer
/// suites; deltas carry the assertions here.
///
/// Exercised registry endpoints: `GET /sync`.
@Suite("SyncCompliance")
struct SyncComplianceTests {
    /// Minimal cursor-holding sink: the engine reads `since` from its
    /// first sink, so cursor behavior stays testable without storage.
    private actor CursorSink: SyncDeltaSink {
        var syncToken: BatchToken?
        func apply(_ delta: SyncDelta) async throws {
            syncToken = delta.nextBatch
        }
        func applySliding(_ delta: SyncDelta) async throws {}
    }

    @Test("Initial sync parses rooms and advances the token")
    func initialSync() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.stageMessage(body: "hello")
            await world.stageMessage(body: "world")
            let (sync, _, _, _) = await harness.syncClient()
            #expect(await sync.lastSuccessfulResponseAt() == nil)
            let sink = CursorSink()
            await sync.addDeltaSink(sink)
            let delta = try await sync.syncOnce()
            #expect(await sync.lastSuccessfulResponseAt() != nil)
            #expect(delta.nextBatch.value == "s1")
            #expect(await sink.syncToken?.value == "s1")
            let timeline = delta.joined[RoomId(unchecked: "!room:test")]?.timeline
            #expect(timeline?.count == 2)
            #expect(timeline?.map(\.eventId.value) == ["$e1:test", "$e2:test"])
        }
    }

    @Test("Batches advance monotonically across syncs")
    func batchesAdvance() async throws {
        try await withHarness { harness in
            let (sync, _, _, _) = await harness.syncClient()
            var batches: [String] = []
            for _ in 0..<3 {
                batches.append(try await sync.syncOnce().nextBatch.value)
            }
            #expect(batches == ["s1", "s2", "s3"])
        }
    }

    @Test("Sync reports a chosen presence, and the server default otherwise")
    func syncPresence() async throws {
        try await withHarness { harness in
            let (sync, _, _, _) = await harness.syncClient()
            _ = try await sync.syncOnce()
            await sync.setPresence(.unavailable)
            _ = try await sync.syncOnce()
            await sync.setPresence(nil)
            _ = try await sync.syncOnce()
            let syncs = await harness.requests.filter { $0.path == "/_matrix/client/v3/sync" }
            #expect(syncs.map { $0.query["set_presence"] } == [nil, "unavailable", nil])
        }
    }

    @Test("Sync sends the stored cursor as since")
    func sinceCursor() async throws {
        try await withHarness { harness in
            let (sync, _, _, _) = await harness.syncClient()
            let sink = CursorSink()
            await sync.addDeltaSink(sink)
            _ = try await sync.syncOnce()
            _ = try await sync.syncOnce()
            let syncs = await harness.requests.filter { $0.path == "/_matrix/client/v3/sync" }
            #expect(syncs.count == 2)
            #expect(syncs[0].query["since"] == nil)
            #expect(syncs[1].query["since"] == "s1")
            #expect(await sink.syncToken?.value == "s2")
        }
    }

    @Test("To-device queue drains in order, exactly once")
    func toDeviceDrain() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.queueToDevice(BasicEvent(
                type: "m.room_key", sender: UserId(unchecked: "@bob:test"),
                content: ["session_id": .string("s1")]))
            await world.queueToDevice(BasicEvent(
                type: "m.room_key", sender: UserId(unchecked: "@bob:test"),
                content: ["session_id": .string("s2")]))
            let (sync, _, _, _) = await harness.syncClient()
            let log = HookLog()
            await sync.setCryptoHooks(log.hooks())
            let delta = try await sync.syncOnce()
            #expect(delta.toDevice.count == 2)
            let batches = await log.toDeviceBatches
            #expect(batches.count == 1)
            #expect(batches.first?.map { $0.content["session_id"]?.stringValue } == ["s1", "s2"])
            // Drained: the next sync delivers nothing and fires no hook.
            _ = try await sync.syncOnce()
            #expect(await log.toDeviceBatches.count == 1)
        }
    }

    @Test("Device lists and key counts reach hooks, lists clear after")
    func deviceLists() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.setDeviceLists(
                changed: [UserId(unchecked: "@bob:test")],
                left: [UserId(unchecked: "@carol:test")])
            await world.setOTKCount(50)
            let (sync, _, _, _) = await harness.syncClient()
            let log = HookLog()
            await sync.setCryptoHooks(log.hooks())
            let delta = try await sync.syncOnce()
            #expect(delta.deviceChanged == [UserId(unchecked: "@bob:test")])
            #expect(delta.deviceLeft == [UserId(unchecked: "@carol:test")])
            #expect(delta.signedKeyCount == 50)
            #expect(await log.deviceLists.count == 1)
            #expect(await log.keyCounts == [50])
            // Lists clear; key counts persist.
            _ = try await sync.syncOnce()
            #expect(await log.deviceLists.count == 1)
            #expect(await log.keyCounts == [50, 50])
        }
    }

    @Test("Filter encodes into the sync query")
    func filterQuery() async throws {
        try await withHarness { harness in
            let (sync, _, _, _) = await harness.syncClient()
            _ = try await sync.syncOnce(filter: SyncFilter(
                room: RoomFilter(timeline: RoomEventFilter(limit: 10)),
                eventFields: ["type", "content"]))
            let syncs = await harness.requests.filter { $0.path == "/_matrix/client/v3/sync" }
            let filter = try #require(syncs.first?.query["filter"])
            #expect(filter.contains("event_fields"))
            #expect(filter.contains("limit"))
        }
    }

    @Test("Unauthenticated sync throws before networking")
    func syncRequiresAuth() async {
        let transport = MatrixTransport(homeserver: URL(string: "https://example.com")!)
        let session = Session(
            homeserver: URL(string: "https://example.com")!,
            userId: UserId(unchecked: "@a:b"),
            deviceId: DeviceId("D"),
            accessToken: "")
        let sync = SyncClient(
            connection: SyncConnection(transport: transport, session: session),
            session: session)
        await #expect(throws: MatrixError.notAuthenticated) {
            try await sync.syncOnce()
        }
        try? await transport.shutdown()
    }

    struct SyncErrorCase: Sendable {
        var status: Int
        var body: String
        var check: @Sendable (MatrixError) -> Bool
    }

    static let syncErrorCases: [SyncErrorCase] = [
        SyncErrorCase(
            status: 401,
            body: #"{"errcode":"M_UNKNOWN_TOKEN","error":"token dead"}"#,
            check: { $0 == .unknownToken(softLogout: nil) }),
        SyncErrorCase(
            status: 401,
            body: #"{"errcode":"M_UNKNOWN_TOKEN","error":"gone","soft_logout":true}"#,
            check: { $0 == .unknownToken(softLogout: true) }),
        SyncErrorCase(
            status: 429,
            body: #"{"errcode":"M_LIMIT_EXCEEDED","error":"slow"}"#,
            check: { if case .rateLimited = $0 { return true }; return false }),
        SyncErrorCase(
            status: 400,
            body: #"{"errcode":"M_BAD_JSON","error":"bad"}"#,
            check: { $0 == .serverError(code: "M_BAD_JSON", message: "bad", retryAfter: nil) }),
    ]

    @Test("Sync maps error bodies onto MatrixError", arguments: syncErrorCases)
    func syncErrors(_ c: SyncErrorCase) async throws {
        try await withHarness { harness in
            await harness.setOverride(
                method: "GET", path: "/_matrix/client/v3/sync",
                response: .raw(c.body, status: c.status))
            let (sync, _, _, _) = await harness.syncClient()
            do {
                _ = try await sync.syncOnce()
                Issue.record("expected throw")
            } catch let error as MatrixError {
                #expect(c.check(error))
            }
        }
    }

    @Test("Start streams deltas until stopped")
    func startStop() async throws {
        try await withHarness { harness in
            let world = await harness.world
            await world.stageMessage(body: "live")
            let (sync, _, _, _) = await harness.syncClient()
            let stream = try await sync.start()
            var seen: [String] = []
            for await delta in stream {
                seen.append(delta.nextBatch.value)
                if seen.count == 2 { break }
            }
            await sync.stop()
            #expect(seen == ["s1", "s2"])
            #expect(await sync.isRunning == false)
            #expect(await sync.lastSuccessfulResponseAt() != nil)
        }
    }

    @Test("A failed store write replays the same sync events before advancing since")
    func failedStoreWriteReplays() async throws {
        try await withHarness { harness in
            let world = await harness.world
            let message = await world.stageMessage(body: "must not skip")
            let (sync, _, _, _) = await harness.syncClient()
            let store = FailOnceSyncSink()
            await sync.addDeltaSink(store)
            let stream = try await sync.start()
            var delivered: SyncDelta?
            for await delta in stream {
                delivered = delta
                break
            }
            await sync.stop()

            let requests = await harness.requests.filter { $0.path == "/_matrix/client/v3/sync" }
            #expect(requests.count == 2)
            #expect(requests.allSatisfy { $0.query["since"] == nil })
            #expect(await store.applyCount == 2)
            #expect(await store.syncToken == delivered?.nextBatch)
            #expect(delivered?.joined[RoomId(unchecked: "!room:test")]?.timeline.contains {
                $0.eventId == message.eventId
            } == true)
        }
    }

    @Test("A one-shot sync reports a failed store write without advancing the cursor")
    func oneShotStoreFailure() async throws {
        try await withHarness { harness in
            let (sync, _, _, _) = await harness.syncClient()
            let store = FailOnceSyncSink()
            await sync.addDeltaSink(store)
            await #expect(throws: MatrixError.self) {
                try await sync.syncOnce()
            }
            #expect(await sync.lastSuccessfulResponseAt() != nil)
            #expect(await store.syncToken == nil)
            let delta = try await sync.syncOnce()
            let requests = await harness.requests.filter { $0.path == "/_matrix/client/v3/sync" }
            #expect(requests.count == 2)
            #expect(requests.allSatisfy { $0.query["since"] == nil })
            #expect(await store.syncToken == delta.nextBatch)
        }
    }

    @Test("A failed HTTP response does not advance the response heartbeat")
    func failedResponseDoesNotAdvanceHeartbeat() async throws {
        try await withHarness { harness in
            await harness.setOverride(
                method: "GET", path: "/_matrix/client/v3/sync",
                response: .matrixError(
                    code: "M_UNKNOWN", message: "temporary failure", status: 503))
            let (sync, _, _, _) = await harness.syncClient()
            await #expect(throws: MatrixError.self) {
                try await sync.syncOnce()
            }
            #expect(await sync.lastSuccessfulResponseAt() == nil)
        }
    }

    @Test("Fatal token errors end the stream via onError")
    func fatalError() async throws {
        actor ErrorBox {
            var error: MatrixError?
            func set(_ error: MatrixError) { self.error = error }
        }
        actor DoneBox {
            var ended = false
            func finish() { ended = true }
        }
        try await withHarness { harness in
            let (_, connection, _, _) = await harness.syncClient()
            await harness.setOverride(
                method: "GET", path: "/_matrix/client/v3/sync",
                response: .matrixError(
                    code: "M_UNKNOWN_TOKEN", message: "dead", status: 401))
            let box = ErrorBox()
            let done = DoneBox()
            let stream = await connection.stream(since: nil) { error in
                Task { await box.set(error) }
            }
            Task {
                for await _ in stream { }
                await done.finish()
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while await !done.ended, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            #expect(await done.ended)
            #expect(await box.error == .unknownToken(softLogout: nil))
            await connection.stop()
        }
    }
}
