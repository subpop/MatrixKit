import Foundation
import Testing

import MatrixKitTesting
@testable import MatrixKit

@Suite("Transport lanes")
struct TransportLaneTests {
    @Test("Default pool limits reserve capacity for each lane")
    func defaultConfiguration() {
        let configuration = MatrixTransport.Configuration()
        #expect(configuration.interactiveHTTP1ConnectionsPerHostSoftLimit == 3)
        #expect(configuration.syncHTTP1ConnectionsPerHostSoftLimit == 2)
        #expect(configuration.backgroundHTTP1ConnectionsPerHostSoftLimit == 2)
    }

    @Test("A held media request does not block interactive API traffic")
    func mediaDoesNotBlockInteractive() async throws {
        try await withHarness { harness in
            let configuration = MatrixTransport.Configuration(
                interactiveHTTP1ConnectionsPerHostSoftLimit: 1,
                syncHTTP1ConnectionsPerHostSoftLimit: 1,
                backgroundHTTP1ConnectionsPerHostSoftLimit: 1)
            let (auth, session, transport) = await harness.authClient(
                transportConfiguration: configuration)
            let media = MediaClient(transport: transport, session: session)
            let expected = Data("media".utf8)
            await harness.world.seedMedia(
                server: "example.org", id: "blob", bytes: expected)
            await harness.holdNextRequest(
                method: "GET",
                path: "/_matrix/client/v1/media/download/example.org/blob")

            let mediaRequest = Task {
                try await media.download(MXCURI("mxc://example.org/blob"))
            }
            await harness.waitForHeldRequest()
            let user = try await auth.whoAmI()
            #expect(user.userId.value == "@alice:test")

            await harness.releaseHeldRequest()
            #expect(try await mediaRequest.value == expected)
        }
    }

    @Test("A held member-list request does not block interactive API traffic")
    func memberListDoesNotBlockInteractive() async throws {
        try await withHarness { harness in
            let configuration = MatrixTransport.Configuration(
                interactiveHTTP1ConnectionsPerHostSoftLimit: 1,
                syncHTTP1ConnectionsPerHostSoftLimit: 1,
                backgroundHTTP1ConnectionsPerHostSoftLimit: 1)
            let (auth, session, transport) = await harness.authClient(
                transportConfiguration: configuration)
            let roomId = RoomId(unchecked: "!room:test")
            let membersPath =
                "/_matrix/client/v3/rooms/\(roomId.pathSegmentEncoded)/members"
            let rooms = RoomClient(transport: transport, session: session)
            await harness.holdNextRequest(method: "GET", path: membersPath)

            let memberRequest = Task { try await rooms.members(roomId) }
            await harness.waitForHeldRequest()
            let user = try await auth.whoAmI()
            #expect(user.userId.value == "@alice:test")

            await harness.releaseHeldRequest()
            _ = try? await memberRequest.value
        }
    }

    @Test("A held sync request does not block interactive API traffic")
    func syncDoesNotBlockInteractive() async throws {
        try await withHarness { harness in
            let configuration = MatrixTransport.Configuration(
                interactiveHTTP1ConnectionsPerHostSoftLimit: 1,
                syncHTTP1ConnectionsPerHostSoftLimit: 1,
                backgroundHTTP1ConnectionsPerHostSoftLimit: 1)
            let (auth, session, transport) = await harness.authClient(
                transportConfiguration: configuration)
            let connection = SyncConnection(transport: transport, session: session)
            await harness.holdNextRequest(
                method: "GET", path: "/_matrix/client/v3/sync")

            let syncRequest = Task { try await connection.syncOnce(since: nil) }
            await harness.waitForHeldRequest()
            let user = try await auth.whoAmI()
            #expect(user.userId.value == "@alice:test")

            await harness.releaseHeldRequest()
            _ = try await syncRequest.value
        }
    }
}
