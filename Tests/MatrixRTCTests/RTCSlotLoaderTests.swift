import Foundation
import Synchronization
import Testing
import MatrixKit
import MatrixKitTesting
@testable import MatrixRTC

/// On-demand slot loading for stores that predate slot persistence.
///
/// Exercised registry endpoints: `GET /rooms/{roomId}/state/{eventType}/{stateKey}`,
/// `PUT /rooms/{roomId}/state/{eventType}/{stateKey}`.
@Suite("RTCSlotLoader")
struct RTCSlotLoaderTests {
    static let room = RoomId(unchecked: "!room:test")
    static let open: [String: AnyCodable] = [
        "status": .string("open"), "application": .object(["type": .string("m.call")]),
    ]

    /// In-memory slot store that records adoptions.
    actor MemoryStore: RTCSlotStore {
        var slots: [String: [String: AnyCodable]] = [:]
        var adopted: [String] = []
        init(slots: [String: [String: AnyCodable]] = [:]) { self.slots = slots }
        func storedSlotContents(roomId: RoomId) -> [String: [String: AnyCodable]] { slots }
        func adoptSlot(roomId: RoomId, slotId: String, content: [String: AnyCodable]) {
            adopted.append(slotId)
            slots[slotId] = content
        }
    }

    private func slotRequests(_ harness: Harness) async -> Int {
        await harness.requests.filter {
            $0.method == "GET" && $0.path.contains("/state/m.rtc.slot/")
        }.count
    }

    @Test("A slot missing from the store is fetched once and adopted")
    func fetchesAndAdopts() async throws {
        try await withHarness { harness in
            await harness.world.stageMessage(roomId: Self.room.value, body: "room shell")
            let (roomState, _, _) = await harness.roomStateClient()
            try await roomState.sendStateEvent(
                Self.room, type: "m.rtc.slot", stateKey: CallApplication.slotId,
                content: Self.open)
            let store = MemoryStore()
            let loader = RTCSlotLoader(roomState: roomState, store: store)
            let first = try await loader.slotContents(roomId: Self.room, slotId: CallApplication.slotId)
            #expect(first[CallApplication.slotId] == Self.open)
            #expect(await store.adopted == [CallApplication.slotId])
            // Now stored: no second fetch.
            _ = try await loader.slotContents(roomId: Self.room, slotId: CallApplication.slotId)
            #expect(await slotRequests(harness) == 1)
        }
    }

    @Test("A confirmed absence is remembered until reset")
    func remembersAbsence() async throws {
        try await withHarness { harness in
            await harness.world.stageMessage(roomId: Self.room.value, body: "room shell")
            let (roomState, _, _) = await harness.roomStateClient()
            let store = MemoryStore()
            let loader = RTCSlotLoader(roomState: roomState, store: store)
            for _ in 0..<3 {
                let contents = try await loader.slotContents(
                    roomId: Self.room, slotId: CallApplication.slotId)
                #expect(contents.isEmpty)
            }
            #expect(await slotRequests(harness) == 1)
            #expect(await store.adopted.isEmpty)
            await loader.reset()
            _ = try await loader.slotContents(roomId: Self.room, slotId: CallApplication.slotId)
            #expect(await slotRequests(harness) == 2)
        }
    }

    @Test("Stored slots are used without fetching")
    func storedSlotsSkipFetch() async throws {
        try await withHarness { harness in
            let (roomState, _, _) = await harness.roomStateClient()
            let store = MemoryStore(slots: [CallApplication.slotId: Self.open])
            let loader = RTCSlotLoader(roomState: roomState, store: store)
            let contents = try await loader.slotContents(
                roomId: Self.room, slotId: CallApplication.slotId)
            #expect(contents[CallApplication.slotId] == Self.open)
            #expect(await slotRequests(harness) == 0)
        }
    }

    /// A settable clock.
    final class TestClock: Sendable {
        private let date = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
        func advance(by seconds: TimeInterval) { date.withLock { $0.addTimeInterval(seconds) } }
        var now: Date { date.withLock { $0 } }
    }

    @Test("A failed fetch is remembered briefly before retrying")
    func remembersFailureBriefly() async throws {
        try await withHarness { harness in
            await harness.world.stageMessage(roomId: Self.room.value, body: "room shell")
            let (roomState, _, _) = await harness.roomStateClient()
            let path = "/_matrix/client/v3/rooms/\(Self.room.value.pathSegmentEncoded)/state/m.rtc.slot/"
                + CallApplication.slotId.pathSegmentEncoded
            func failNextFetch() async {
                await harness.setOverride(
                    method: "GET", path: path,
                    response: .matrixError(code: "M_UNKNOWN", message: "boom", status: 500))
            }
            let clock = TestClock()
            let loader = RTCSlotLoader(
                roomState: roomState, store: MemoryStore(), now: { clock.now })
            await failNextFetch()
            for _ in 0..<3 {
                await #expect(throws: MatrixError.self) {
                    _ = try await loader.slotContents(roomId: Self.room, slotId: CallApplication.slotId)
                }
            }
            #expect(await slotRequests(harness) == 1)
            // Once the delay passes, the server is asked again.
            clock.advance(by: RTCSlotLoader.failureRetryDelay)
            await failNextFetch()
            await #expect(throws: MatrixError.self) {
                _ = try await loader.slotContents(roomId: Self.room, slotId: CallApplication.slotId)
            }
            #expect(await slotRequests(harness) == 2)
        }
    }

    @Test("Fetch failures other than not-found propagate")
    func failuresPropagate() async throws {
        try await withHarness { harness in
            let (roomState, _, _) = await harness.roomStateClient(token: nil)
            let loader = RTCSlotLoader(roomState: roomState, store: MemoryStore())
            await #expect(throws: MatrixError.self) {
                _ = try await loader.slotContents(roomId: Self.room, slotId: CallApplication.slotId)
            }
        }
    }
}
