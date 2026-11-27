import Crypto
import Foundation
import MatrixKit

/// Client-Server endpoints of the LiveKit transport (MSC4195): SFU
/// discovery, SFU access tokens, and delegated delayed leaves. Stable
/// endpoints only.
public actor LiveKitService {
    private let client: MatrixClient

    public init(client: MatrixClient) {
        self.client = client
    }

    private func token() async throws(MatrixError) -> String {
        let token = await client.session.accessToken
        guard !token.isEmpty else { throw .notAuthenticated }
        return token
    }

    /// The homeserver's LiveKit SFUs in its preference order
    /// (`GET /_matrix/client/v1/rtc/transports`, MSC4143). Other
    /// transport types and malformed entries are skipped.
    public func localTransports() async throws(MatrixError) -> [LiveKitTransport] {
        let response: TransportsResponse = try await client.transport.send(
            .get, path: "/_matrix/client/v1/rtc/transports", accessToken: try await token())
        return response.transports.compactMap { $0.objectValue.flatMap(RTCTransport.init) }
            .compactMap(LiveKitTransport.init)
    }

    /// A LiveKit access token for one SFU
    /// (`POST /_matrix/client/v1/rtc/livekit/get_token`). The token
    /// grants subscribing, plus publishing when the server allows it, in
    /// the LiveKit room the server derives for this slot. `serverName`
    /// is the server owning the SFU; nil means our own.
    public func token(
        for sfu: LiveKitSFU, roomId: RoomId, slotId: String, memberId: String
    ) async throws(MatrixError) -> String {
        let response: TokenResponse = try await client.transport.send(
            .post, path: "/_matrix/client/v1/rtc/livekit/get_token",
            body: TokenRequest(
                serverName: sfu.serverName, url: sfu.url.absoluteString,
                roomId: roomId.value, slotId: slotId, memberId: memberId),
            accessToken: try await token())
        return response.jwt
    }

    /// Hand a scheduled delayed leave to the homeserver, which restarts
    /// it while our participant is connected to its SFU and sends it
    /// once we disconnect
    /// (`POST /_matrix/client/v1/rtc/livekit/delegate_delayed_leave`).
    /// Only local SFUs support delegation; servers may reject delays
    /// under an hour with `M_INVALID_PARAM`.
    public func delegateDelayedLeave(
        sfuURL: URL, roomId: RoomId, slotId: String, memberId: String, delayId: String
    ) async throws(MatrixError) {
        let _: EmptyResponse = try await client.transport.send(
            .post, path: "/_matrix/client/v1/rtc/livekit/delegate_delayed_leave",
            body: DelegateRequest(
                url: sfuURL.absoluteString, roomId: roomId.value, slotId: slotId,
                memberId: memberId, delayId: delayId),
            accessToken: try await token())
    }

    private struct TransportsResponse: Decodable {
        var transports: [AnyCodable]
    }

    private struct TokenRequest: Encodable {
        var serverName: String?
        var url: String
        var roomId: String
        var slotId: String
        var memberId: String

        private enum CodingKeys: String, CodingKey {
            case serverName = "server_name"
            case url
            case roomId = "room_id"
            case slotId = "slot_id"
            case memberId = "member_id"
        }
    }

    private struct TokenResponse: Decodable {
        var jwt: String
    }

    private struct DelegateRequest: Encodable {
        var url: String
        var roomId: String
        var slotId: String
        var memberId: String
        var delayId: String

        private enum CodingKeys: String, CodingKey {
            case url
            case roomId = "room_id"
            case slotId = "slot_id"
            case memberId = "member_id"
            case delayId = "delay_id"
        }
    }
}

/// One LiveKit SFU to connect to, and the server to ask for its token.
public struct LiveKitSFU: Hashable, Sendable {
    public var url: URL
    /// The server that owns the SFU; nil means our own homeserver.
    public var serverName: String?

    public init(url: URL, serverName: String?) {
        self.url = url
        self.serverName = serverName
    }
}

/// Pure LiveKit transport rules from MSC4195.
public enum LiveKitTransportRules {
    /// The LiveKit participant identity of a member:
    /// unpadded base64 of SHA-256 over the canonical JSON array
    /// `[sender, member.id]`. Clients map LiveKit participants to
    /// `m.rtc.member` events with it; including `sender` stops users
    /// impersonating other people's member IDs.
    public static func participantIdentity(sender: UserId, memberId: String) -> String {
        // Canonical JSON of an array of two strings cannot fail.
        let canonical = (try? CryptoPrimitives.canonicalJSON([sender.value, memberId])) ?? Data()
        let digest = Data(SHA256.hash(data: canonical))
        return digest.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    /// The transport to publish on: the first SFU our homeserver offers,
    /// else one another joined member publishes on, marked with the
    /// owning server's name so peers request tokens from it. Nil when
    /// no SFU is reachable at all.
    public static func publishTransport(
        local: [LiveKitTransport], members: [RTCJoinedMember]
    ) -> LiveKitTransport? {
        if let first = local.first { return LiveKitTransport(url: first.url) }
        for member in members {
            for transport in member.member.transports?.published ?? [] {
                guard let livekit = LiveKitTransport(transport) else { continue }
                return LiveKitTransport(
                    url: livekit.url,
                    serverName: livekit.tokenServerName(sender: member.sender))
            }
        }
        return nil
    }

    /// Every SFU joined members publish on, plus our own, one entry per
    /// SFU URL: subscribing needs a connection to each publisher's SFU,
    /// and one token per SFU covers both publishing and subscribing.
    /// Our own publish target comes first. `ownServerName` resolves
    /// members on our server to a nil (local) server name.
    public static func connectionTargets(
        publishing own: LiveKitTransport?, members: [RTCJoinedMember], ownServerName: String?
    ) -> [LiveKitSFU] {
        var seen: Set<URL> = []
        var targets: [LiveKitSFU] = []
        func add(_ url: URL, _ serverName: String?) {
            guard seen.insert(url).inserted else { return }
            targets.append(LiveKitSFU(url: url, serverName: serverName == ownServerName ? nil : serverName))
        }
        if let own { add(own.url, own.serverName) }
        for member in members {
            for transport in member.member.transports?.published ?? [] {
                guard let livekit = LiveKitTransport(transport) else { continue }
                add(livekit.url, livekit.tokenServerName(sender: member.sender))
            }
        }
        return targets
    }
}
