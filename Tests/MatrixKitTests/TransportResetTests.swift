import Foundation
import Testing

import MatrixKitTesting
@testable import MatrixKit

@Suite("TransportReset")
struct TransportResetTests {
    @Test("Requests succeed on the fresh pool after a reset")
    func requestsSucceedAfterReset() async throws {
        try await withHarness { harness in
            let (auth, session, transport) = await harness.authClient()
            let media = MediaClient(transport: transport, session: session)
            let expectedMedia = Data("after reset".utf8)
            await harness.world.seedMedia(
                server: "example.org", id: "after-reset", bytes: expectedMedia)
            _ = try await auth.whoAmI()
            await transport.resetConnections()
            _ = try await auth.whoAmI()
            #expect(try await media.download(
                MXCURI("mxc://example.org/after-reset")) == expectedMedia)
            _ = try await SyncConnection(transport: transport, session: session)
                .syncOnce(since: nil)
        }
    }
}
