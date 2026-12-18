import AsyncHTTPClient
import Foundation
import NIOCore
import NIOHTTP1
import os

private nonisolated let roomStateRequestSignposter = OSSignposter(
    subsystem: "app.subpop.Relay.performance", category: "RoomStateRequest")

/// Actor wrapping `AsyncHTTPClient` for Matrix Client-Server API calls.
///
/// Single-shot requests (no automatic retry — callers own backoff). Maps
/// HTTP statuses and Matrix error bodies onto `MatrixError`.
public actor MatrixTransport {
    private struct InFlightRequest: Sendable {
        let id: String
        let lane: RequestLane
        let method: String
        let path: String
        let startedAt: ContinuousClock.Instant
    }

    private struct Clients {
        let interactive: HTTPClient
        let sync: HTTPClient
        let background: HTTPClient

        func client(for lane: RequestLane) -> HTTPClient {
            switch lane {
            case .interactive: interactive
            case .sync: sync
            case .background: background
            }
        }

        var all: [HTTPClient] { [interactive, sync, background] }
    }

    /// Request lanes use independent per-host connection pools. HTTP/1
    /// connection limits are soft; HTTP/2 multiplexes requests as streams.
    public struct Configuration: Sendable, Equatable {
        /// HTTP/1 soft limit for interactive requests.
        public let interactiveHTTP1ConnectionsPerHostSoftLimit: Int
        /// HTTP/1 soft limit for long-poll sync requests.
        public let syncHTTP1ConnectionsPerHostSoftLimit: Int
        /// HTTP/1 soft limit for media and other bulk requests.
        public let backgroundHTTP1ConnectionsPerHostSoftLimit: Int

        public init(
            interactiveHTTP1ConnectionsPerHostSoftLimit: Int = 3,
            syncHTTP1ConnectionsPerHostSoftLimit: Int = 2,
            backgroundHTTP1ConnectionsPerHostSoftLimit: Int = 2
        ) {
            precondition(interactiveHTTP1ConnectionsPerHostSoftLimit > 0)
            precondition(syncHTTP1ConnectionsPerHostSoftLimit > 0)
            precondition(backgroundHTTP1ConnectionsPerHostSoftLimit > 0)
            self.interactiveHTTP1ConnectionsPerHostSoftLimit =
                interactiveHTTP1ConnectionsPerHostSoftLimit
            self.syncHTTP1ConnectionsPerHostSoftLimit =
                syncHTTP1ConnectionsPerHostSoftLimit
            self.backgroundHTTP1ConnectionsPerHostSoftLimit =
                backgroundHTTP1ConnectionsPerHostSoftLimit
        }
    }

    /// A request's pool lane. Requests are isolated, not preempted.
    /// Background includes media and explicitly marked bulk reads.
    public enum RequestLane: String, Sendable {
        case interactive
        case sync
        case background
    }

    private var clients: Clients
    private let ownsClients: Bool
    private let configuration: Configuration
    private let homeserver: URL
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private let clock = ContinuousClock()
    private var inFlightRequests: [String: InFlightRequest] = [:]

    /// Maximum response body to buffer in memory (64 MiB). Initial syncs on
    /// large homeservers (matrix.org) can exceed 10 MiB of full room state;
    /// pair with a lean `SyncFilter` (lazy members, small timeline) instead.
    private let maxBodyBytes = 64 * 1024 * 1024

    /// Body bytes kept in error snippets (truncated). Trace logs render
    /// full redacted bodies instead.
    private let maxLogBytes = 2048

    /// Token refresher consulted when a homeserver API call fails with
    /// an unknown/expired token. Reports whether a rotation landed, the
    /// refresh token was rejected (the session is dead server-side, so
    /// the request fails fast), or the attempt failed transiently (one
    /// re-check after a beat). Homeserver endpoints only — auth
    /// endpoints (`postForm`, `postJSON`) never retry, since refresh
    /// itself flows through them.
    private var tokenRefresher: TokenRefresher?

    /// Round-trip estimate from successful, latency-bound requests.
    private var latency = LatencyEstimator()
    /// When the homeserver last answered anything, sync included.
    private var lastResponseAt: Date?

    /// The connection's current health: a request timeout scaled to
    /// measured latency, and when the server last answered.
    public var networkHealth: NetworkHealth {
        NetworkHealth(requestTimeout: latency.timeout, lastResponseAt: lastResponseAt)
    }

    /// Install the token refresher (wired by `MatrixClient` to
    /// `auth.refresh` plus the session token read).
    public func setTokenRefresher(_ refresher: TokenRefresher?) {
        tokenRefresher = refresher
    }

    /// JSON keys whose values are redacted in debug logs.
    private static let sensitiveKeys: Set<String> = [
        "password", "access_token", "refresh_token", "token", "session",
        "code", "device_code",
    ]

    /// Create a transport. By default MatrixKit owns three clients with
    /// independent interactive, sync, and background pools.
    ///
    /// All traffic logs to unified logging (`MatrixKitLog.transport`):
    /// request/response lines and redacted bodies at trace level,
    /// decode/HTTP failures at error level. Filter with Console.app or
    /// `log stream --predicate 'subsystem == "app.subpop.MatrixKit"'`.
    ///
    /// Passing `client` preserves the legacy shared-client behavior; the
    /// caller owns that client and pool-lane isolation is disabled.
    public init(
        homeserver: URL,
        client: HTTPClient? = nil,
        configuration: Configuration = .init()
    ) {
        self.homeserver = homeserver
        self.configuration = configuration
        if let client {
            self.clients = Clients(interactive: client, sync: client, background: client)
            self.ownsClients = false
        } else {
            self.clients = Self.makeClients(configuration)
            self.ownsClients = true
        }
        let decoder = JSONDecoder()
        self.decoder = decoder
        let encoder = JSONEncoder()
        self.encoder = encoder
    }

    /// Release the underlying HTTP clients if MatrixKit created them. Must
    /// be called before the transport is deinitialized, otherwise
    /// AsyncHTTPClient traps.
    public func shutdown() async throws {
        guard ownsClients else { return }
        try await Self.shutdown(clients)
    }

    /// Drop every pooled connection and start with a fresh pool.
    ///
    /// Connections can die silently while the machine sleeps or the
    /// network changes; the pool keeps handing them out, so requests
    /// queue behind them until `getConnectionFromPoolTimeout`.
    /// AsyncHTTPClient has no public pool flush, so this replaces all
    /// clients and shuts the old ones down, which fails their in-flight
    /// requests. No-op for a caller-supplied client.
    public func resetConnections() async {
        guard ownsClients else { return }
        let stale = clients
        clients = Self.makeClients(configuration)
        try? await Self.shutdown(stale)
    }

    private static func makeClients(_ configuration: Configuration) -> Clients {
        func makeClient(softLimit: Int) -> HTTPClient {
            var clientConfiguration = HTTPClient.Configuration()
            clientConfiguration.connectionPool
                .concurrentHTTP1ConnectionsPerHostSoftLimit = softLimit
            return HTTPClient(
                eventLoopGroupProvider: .singleton,
                configuration: clientConfiguration)
        }

        return Clients(
            interactive: makeClient(
                softLimit: configuration.interactiveHTTP1ConnectionsPerHostSoftLimit),
            sync: makeClient(
                softLimit: configuration.syncHTTP1ConnectionsPerHostSoftLimit),
            background: makeClient(
                softLimit: configuration.backgroundHTTP1ConnectionsPerHostSoftLimit))
    }

    private static func shutdown(_ clients: Clients) async throws {
        var firstError: (any Error)?
        for client in clients.all {
            do {
                try await client.shutdown()
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    /// Requests submitted to AsyncHTTPClient in this lane. AsyncHTTPClient
    /// doesn't expose whether each request is waiting for a connection or
    /// already using one, so this is an in-flight snapshot rather than a
    /// pool-queue snapshot.
    private func inFlightSummary(
        in lane: RequestLane, excluding requestID: String,
        at now: ContinuousClock.Instant
    ) -> (count: Int, description: String) {
        let pending = inFlightRequests.values
            .filter {
                (!ownsClients || $0.lane == lane) && $0.id != requestID
            }
            .sorted { $0.startedAt < $1.startedAt }
        let description = pending.map {
            "\($0.id) \($0.method) \($0.path) age=\($0.startedAt.duration(to: now))"
        }.joined(separator: "; ")
        return (pending.count, description)
    }

    // MARK: - Log classification

    /// Coarse endpoint class attached as `http.kind` log metadata, so
    /// consumers can filter transport trace events (e.g. isolate
    /// to-device traffic while debugging verification).
    enum HTTPLogKind: String, Sendable {
        case toDevice = "toDevice"
        case keys = "keys"
        case sync = "sync"
        case media = "media"
        case auth = "auth"
    }

    /// Classify a request path (or absolute URL) for log filtering.
    /// Returns nil for endpoints outside the known classes; those log
    /// without an `http.kind` tag.
    static func endpointKind(for pathOrURL: String) -> HTTPLogKind? {
        if pathOrURL.contains("/sendToDevice/") { return .toDevice }
        if pathOrURL.contains("/keys/") || pathOrURL.contains("/room_keys/") {
            return .keys
        }
        if pathOrURL.contains("/sync") { return .sync }
        if pathOrURL.contains("/media/") { return .media }
        if pathOrURL.contains("/login") || pathOrURL.contains("/logout")
            || pathOrURL.contains("/register") || pathOrURL.contains("/refresh")
            || pathOrURL.contains("/.well-known/") || pathOrURL.contains("/versions")
            || pathOrURL.contains("/auth_metadata") || pathOrURL.contains("/openid/")
        {
            return .auth
        }
        return nil
    }

    /// Inline endpoint-class tag (`" [sync]"`, …) for transport lines, so
    /// Console predicates can isolate traffic classes (e.g. match
    /// `"[toDevice]"` while debugging verification). Empty for
    /// unclassified endpoints.
    static func kindTag(for pathOrURL: String) -> String {
        guard let kind = endpointKind(for: pathOrURL) else { return "" }
        return " [\(kind.rawValue)]"
    }    // MARK: - Requests

    /// Send a JSON request and decode the JSON response.
    public func send<Response: Decodable>(
        _ method: HTTPMethod,
        path: String,
        query: [String: String]? = nil,
        body: (any Encodable)? = nil,
        accessToken: String? = nil,
        timeoutSeconds: Int = 30,
        lane: RequestLane = .interactive
    ) async throws(MatrixError) -> Response {
        do {
            let (status, data) = try await sendRaw(
                method, path: path, query: query, body: body,
                contentType: body == nil ? nil : "application/json",
                accessToken: accessToken, timeoutSeconds: timeoutSeconds,
                lane: lane
            )
            return try decodeResponse(status: status, data: data, path: path)
        } catch let error {
            guard case .unknownToken = error else { throw error }
            guard let freshToken = await refreshedToken(previous: accessToken) else {
                throw error
            }
            MatrixKitLog.transport.debug(
                "Retrying \(method.rawValue, privacy: .public) \(path, privacy: .public) after token refresh"
            )
            let (status, data) = try await sendRaw(
                method, path: path, query: query, body: body,
                contentType: body == nil ? nil : "application/json",
                accessToken: freshToken, timeoutSeconds: timeoutSeconds,
                lane: lane
            )
            return try decodeResponse(status: status, data: data, path: path)
        }
    }

    /// Send a request with raw bytes and return the raw response body.
    ///
    /// When `onProgress` is set, the body streams in chunks and the
    /// callback receives the upload fraction (`sent / total`, ending at
    /// 1) as the channel drains. `nil` (the default) sends single-shot
    /// with no callbacks.
    public func sendBytes(
        _ method: HTTPMethod,
        path: String,
        query: [String: String]? = nil,
        bytes: Data,
        contentType: String,
        accessToken: String? = nil,
        timeoutSeconds: Int = 60,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        lane: RequestLane = .interactive
    ) async throws(MatrixError) -> (status: Int, data: Data) {
        let (status, data) = try await sendRaw(
            method, path: path, query: query, rawBody: bytes,
            contentType: contentType, accessToken: accessToken,
            timeoutSeconds: timeoutSeconds, lane: lane, onProgress: onProgress
        )
        if status == 401,
           let errorBody = try? decoder.decode(MatrixErrorBody.self, from: data),
           case .unknownToken = mapErrorBody(errorBody, status: status) {
            if let freshToken = await refreshedToken(previous: accessToken) {
                MatrixKitLog.transport.debug(
                    "Retrying \(method.rawValue, privacy: .public) \(path, privacy: .public) after token refresh"
                )
                return try await sendRaw(
                    method, path: path, query: query, rawBody: bytes,
                    contentType: contentType, accessToken: freshToken,
                    timeoutSeconds: timeoutSeconds, lane: lane, onProgress: onProgress
                )
            }
        }
        return (status, data)
    }

    // MARK: - Internals

    /// Consult the token refresher after an unknown-token failure and
    /// return the access token to retry with, or nil to surface the
    /// original error. A rejected refresh token fails fast — the
    /// session is dead server-side, so neither a retry nor a beat can
    /// help. A transient failure gets one re-check after a beat,
    /// covering a concurrent rotation that is still landing.
    private func refreshedToken(previous: String?) async -> String? {
        guard let refresher = tokenRefresher else { return nil }
        var outcome = await refresher()
        if case .transient = outcome {
            try? await Task.sleep(for: .milliseconds(500))
            outcome = await refresher()
        }
        guard case .refreshed(let token) = outcome, !token.isEmpty, token != previous else {
            return nil
        }
        return token
    }

    private func sendRaw(
        _ method: HTTPMethod,
        path: String,
        query: [String: String]?,
        body: (any Encodable)? = nil,
        rawBody: Data? = nil,
        contentType: String?,
        accessToken: String?,
        timeoutSeconds: Int,
        lane: RequestLane,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws(MatrixError) -> (status: Int, data: Data) {
        let urlString = try buildURL(path: path, query: query)

        let bodyData: Data?
        if let rawBody {
            bodyData = rawBody
        } else if let body {
            do {
                bodyData = try encoder.encode(body)
            } catch {
                throw .encodingError(error.localizedDescription)
            }
        } else {
            bodyData = nil
        }
        // Bodies always stream: verbosity is the consumer's job
        // (Console.app level filters, `log stream --level`).
        let preview = bodyData.map { Self.redactedPreview($0, limit: nil) }
        return try await execute(
            urlString: urlString, method: method, bodyData: bodyData,
            contentType: contentType, accessToken: accessToken,
            timeoutSeconds: timeoutSeconds, pathForLog: path,
            bodyPreview: preview, onProgress: onProgress, lane: lane
        )
    }

    /// POST form-urlencoded fields to an absolute URL. OAuth/OIDC issuer
    /// endpoints live outside the homeserver, and their error bodies aren't
    /// Matrix-shaped, so raw status + body are returned for the caller to
    /// map. The logged preview masks sensitive values.
    public func postForm(
        url: String,
        form: [String: String],
        timeoutSeconds: Int = 30,
        lane: RequestLane = .interactive
    ) async throws(MatrixError) -> (status: Int, data: Data) {
        let pairs = form.sorted(by: { $0.key < $1.key })
        let bodyString = pairs
            .map { "\($0.key.queryEncoded)=\($0.value.queryEncoded)" }
            .joined(separator: "&")
        let preview = pairs
            .map { key, value in
                "\(key)=\(Self.sensitiveKeys.contains(key.lowercased()) ? "<redacted>" : value)"
            }
            .joined(separator: "&")
        return try await execute(
            urlString: url, method: .post, bodyData: Data(bodyString.utf8),
            contentType: "application/x-www-form-urlencoded",
            accessToken: nil, timeoutSeconds: timeoutSeconds,
            pathForLog: url, bodyPreview: preview, lane: lane
        )
    }

    /// POST a JSON body to an absolute URL, returning raw status + body
    /// (for non-Matrix-shaped endpoints such as RFC 7591 registration).
    public func postJSON(
        url: String,
        body: (any Encodable)? = nil,
        timeoutSeconds: Int = 30,
        lane: RequestLane = .interactive
    ) async throws(MatrixError) -> (status: Int, data: Data) {
        let bodyData: Data?
        if let body {
            do {
                bodyData = try encoder.encode(body)
            } catch {
                throw .encodingError(error.localizedDescription)
            }
        } else {
            bodyData = nil
        }
        // Bodies always stream: verbosity is the consumer's job
        // (Console.app level filters, `log stream --level`).
        let preview = bodyData.map { Self.redactedPreview($0, limit: nil) }
        return try await execute(
            urlString: url, method: .post, bodyData: bodyData,
            contentType: bodyData == nil ? nil : "application/json",
            accessToken: nil, timeoutSeconds: timeoutSeconds,
            pathForLog: url, bodyPreview: preview, lane: lane
        )
    }

    /// GET an absolute URL, returning raw status + body (for
    /// non-Matrix-shaped endpoints such as `.well-known/matrix/call`).
    /// The GET twin of `postJSON`.
    public func getData(
        url: String,
        timeoutSeconds: Int = 30,
        lane: RequestLane = .interactive
    ) async throws(MatrixError) -> (status: Int, data: Data) {
        try await execute(
            urlString: url, method: .get, bodyData: nil,
            contentType: nil,
            accessToken: nil, timeoutSeconds: timeoutSeconds,
            pathForLog: url, bodyPreview: nil, lane: lane
        )
    }

    // MARK: - Server discovery

    /// `.well-known/matrix/client` document from the transport's base
    /// authority (spec §server discovery). Only meaningful pre-resolution,
    /// when the base is still the user-declared URL.
    public func wellKnown() async throws(MatrixError) -> ClientWellKnown {
        try await send(.get, path: "/.well-known/matrix/client", timeoutSeconds: 10)
    }

    /// Resolve a user-declared homeserver URL through
    /// `.well-known/matrix/client`: adopt a valid
    /// `m.homeserver.base_url` and validate it with `GET /versions`.
    /// Any failure (missing document, invalid base URL, failed validation)
    /// returns `declared` unchanged, so resolution never breaks login.
    public static func resolveHomeserver(
        declared: URL, configuration: Configuration = .init()
    ) async -> URL {
        guard declared.path == "/" || declared.path.isEmpty else { return declared }
        let probe = MatrixTransport(homeserver: declared, configuration: configuration)
        do {
            let document = try await probe.wellKnown()
            guard let candidate = Self.validatedBaseURL(document) else {
                try? await probe.shutdown()
                return declared
            }
            let check = MatrixTransport(homeserver: candidate, configuration: configuration)
            do {
                let _: ServerVersions = try await check.send(
                    .get, path: "/_matrix/client/versions", timeoutSeconds: 10)
                try? await probe.shutdown()
                try? await check.shutdown()
                return candidate
            } catch {
                try? await probe.shutdown()
                try? await check.shutdown()
                return declared
            }
        } catch {
            try? await probe.shutdown()
            return declared
        }
    }

    /// Test-seam twin of `resolveHomeserver`: `fetch` maps absolute request
    /// URLs to bodies (no network). Same adopt/validate/fallback rules.
    static func resolveHomeserver(
        declared: URL,
        fetch: (@Sendable (URL) async throws -> Data)
    ) async -> URL {
        guard declared.path == "/" || declared.path.isEmpty else { return declared }
        do {
            let body = try await fetch(declared.appending(path: ".well-known/matrix/client"))
            let document = try JSONDecoder().decode(ClientWellKnown.self, from: body)
            guard let candidate = Self.validatedBaseURL(document) else { return declared }
            let versions = try await fetch(candidate.appending(path: "_matrix/client/versions"))
            _ = try JSONDecoder().decode(ServerVersions.self, from: versions)
            return candidate
        } catch {
            return declared
        }
    }

    /// Adopt `m.homeserver.base_url` when it is an absolute URL with an
    /// https scheme (http allowed for loopback only). Anything else —
    /// relative, wrong scheme, missing host — yields nil (keep declared).
    static func validatedBaseURL(_ document: ClientWellKnown) -> URL? {
        guard let url = URL(string: document.homeserver.baseURL),
            let scheme = url.scheme?.lowercased(),
            let host = url.host, !host.isEmpty
        else { return nil }
        let isLoopback = host == "localhost" || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (scheme == "http" && isLoopback) else { return nil }
        return url
    }

    private func execute(
        urlString: String,
        method: HTTPMethod,
        bodyData: Data?,
        contentType: String?,
        accessToken: String?,
        timeoutSeconds: Int,
        pathForLog: String,
        bodyPreview: String?,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        lane: RequestLane
    ) async throws(MatrixError) -> (status: Int, data: Data) {
        let requestID = UUID().uuidString
        let isRoomStateRequest = method == .get
            && pathForLog.hasPrefix("/_matrix/client/v3/rooms/")
            && pathForLog.hasSuffix("/state")
        let state = isRoomStateRequest
            ? roomStateRequestSignposter.beginInterval(
                "getRoomState", id: roomStateRequestSignposter.makeSignpostID())
            : nil
        var result = "failed"
        var requestStartedAt: ContinuousClock.Instant?
        defer {
            inFlightRequests.removeValue(forKey: requestID)
            if let state {
                roomStateRequestSignposter.endInterval(
                    "getRoomState", state, "\(result, privacy: .public)")
            }
        }

        do {
            var request = HTTPClientRequest(url: urlString)
            request.method = NIOHTTP1.HTTPMethod(rawValue: method.rawValue)
            if let contentType {
                request.headers.add(name: "Content-Type", value: contentType)
            }
            request.headers.add(name: "Accept", value: "application/json")
            if let accessToken {
                request.headers.add(name: "Authorization", value: "Bearer \(accessToken)")
            }
            if let bodyData {
                if let onProgress, !bodyData.isEmpty {
                    // Known-length stream: the server sees a normal
                    // `Content-Length` POST; AsyncHTTPClient pulls chunks
                    // as the channel drains, so callbacks track the
                    // upload with chunk granularity.
                    request.body = .stream(
                        UploadProgressSequence(data: bodyData, onProgress: onProgress),
                        length: .known(Int64(bodyData.count)))
                } else {
                    request.body = .bytes(ByteBuffer(bytes: bodyData))
                    if bodyData.isEmpty {
                        onProgress?(1)
                    }
                }
            }
            let kind = Self.kindTag(for: pathForLog)
            let laneTag = lane == .interactive ? "" : " [lane=\(lane.rawValue)]"
            let startedAt = clock.now
            requestStartedAt = startedAt
            inFlightRequests[requestID] = InFlightRequest(
                id: requestID, lane: lane, method: method.rawValue,
                path: pathForLog, startedAt: startedAt)
            MatrixKitLog.transport.trace(
                "→ [\(requestID, privacy: .public)] \(method.rawValue, privacy: .public) \(urlString, privacy: .public)\(kind, privacy: .public)\(laneTag, privacy: .public)"
            )
            MatrixKitLog.transport.trace(
                "  headers: \(Self.redactedHeaders(request.headers), privacy: .private)"
            )
            if let bodyPreview {
                MatrixKitLog.transport.trace(
                    "  body: \(bodyPreview, privacy: .private)"
                )
            }
            let started = ContinuousClock.now
            let response = try await clients.client(for: lane).execute(
                request, timeout: .seconds(Int64(timeoutSeconds)))
            let buffer = try await response.body.collect(upTo: maxBodyBytes)
            let data = Data(buffer.readableBytesView)
            let status = Int(response.status.code)
            lastResponseAt = Date()
            // Long-poll sync waits on purpose and media time tracks size,
            // so neither says anything about latency.
            let endpoint = Self.endpointKind(for: pathForLog)
            if endpoint != .sync, endpoint != .media, (200..<300).contains(status) {
                latency.record(ContinuousClock.now - started)
            }
            result = "status \(status), responseBytes \(data.count)"
            MatrixKitLog.transport.trace(
                "← [\(requestID, privacy: .public)] \(status, privacy: .public) \(method.rawValue, privacy: .public) \(pathForLog, privacy: .public) (\(data.count, privacy: .public) bytes)\(kind, privacy: .public)\(laneTag, privacy: .public)"
            )
            MatrixKitLog.transport.trace(
                "  body: \(Self.redactedPreview(data, limit: nil), privacy: .private)"
            )
            return (status, data)
        } catch let error as MatrixError {
            throw error
        } catch is NIOTooManyBytesError {
            throw .networkError(
                "Response exceeded \(maxBodyBytes / 1024 / 1024) MiB buffer "
                    + "(\(method.rawValue) \(pathForLog)). Use a lean SyncFilter "
                    + "(lazy-load members, small timeline limit) to shrink sync payloads."
            )
        } catch let error as HTTPClientError {
            // `localizedDescription` bridges every case to an opaque
            // "HTTPClientError error 1"; the description names the case
            // (`remoteConnectionClosed`, `readTimeout`, …).
            if error == .getConnectionFromPoolTimeout {
                let now = clock.now
                let inFlight = inFlightSummary(in: lane, excluding: requestID, at: now)
                let elapsed = requestStartedAt.map { $0.duration(to: now) } ?? .zero
                MatrixKitLog.transport.error(
                    "✗ pool acquisition timeout request=\(requestID, privacy: .public) lane=\(lane.rawValue, privacy: .public) \(method.rawValue, privacy: .public) \(pathForLog, privacy: .public) age=\(elapsed, privacy: .public) otherInFlight=\(inFlight.count, privacy: .public) [\(inFlight.description, privacy: .public)]"
                )
            }
            throw .networkError("\(method.rawValue) \(pathForLog): \(error)")
        } catch {
            throw .networkError(error.localizedDescription)
        }
    }

    /// Assemble the request URL. `path` arrives with dynamic segments
    /// already percent-encoded exactly once (see `pathSegmentEncoded`), so
    /// this concatenates strings — never `appendingPathComponent` or a
    /// `URLComponents` parse/serialize round-trip, both of which re-encode
    /// `%` and double-encode segments (`%3A` → `%253A`).
    static func makeURLString(
        base: String, path: String, query: [String: String]?
    ) throws(MatrixError) -> String {
        var root = base
        if root.hasSuffix("/") { root.removeLast() }
        guard path.hasPrefix("/") else {
            throw .invalidURL(base + path)
        }
        var urlString = root + path
        if let query, !query.isEmpty {
            let items = query
                .sorted(by: { $0.key < $1.key })
                .map { "\($0.key.queryEncoded)=\($0.value.queryEncoded)" }
            urlString += "?" + items.joined(separator: "&")
        }
        return urlString
    }

    private func buildURL(path: String, query: [String: String]?) throws(MatrixError) -> String {
        try Self.makeURLString(
            base: homeserver.absoluteString, path: path, query: query)
    }

    private func decodeResponse<Response: Decodable>(
        status: Int, data: Data, path: String
    ) throws(MatrixError) -> Response {
        if (200..<300).contains(status) {
            // Some endpoints (logout, empty PUTs) return an empty body;
            // decoding `{}` covers both `EmptyResponse` and structs whose
            // properties all have defaults.
            let payload = data.isEmpty ? Data("{}".utf8) : data
            do {
                return try decoder.decode(Response.self, from: payload)
            } catch {
                let detail = Self.decodeDetail(error)
                let snippet = Self.redactedPreview(payload, limit: maxLogBytes)
                MatrixKitLog.transport.error(
                    "✗ decode \(path, privacy: .public): \(detail, privacy: .public) | body: \(snippet, privacy: .private)"
                )
                throw .decodingError("\(path): \(detail) | body: \(snippet)")
            }
        }
        throw failure(status: status, data: data, path: path)
    }

    /// Map a non-2xx response to its `MatrixError`: a UIAA challenge, a
    /// standard Matrix error body, or a bare HTTP status.
    public func failure(status: Int, data: Data, path: String) -> MatrixError {
        // A 401 with `flows` is a UIAA challenge, not an error.
        if status == 401,
            let challenge = try? decoder.decode(UIAAChallenge.self, from: data)
        {
            return .uiaa(challenge)
        }
        // Try a Matrix error body first.
        if let errorBody = try? decoder.decode(MatrixErrorBody.self, from: data) {
            return mapErrorBody(errorBody, status: status)
        }
        let bodyString = Self.redactedPreview(data, limit: maxLogBytes)
        MatrixKitLog.transport.error(
            "✗ HTTP \(status, privacy: .public) \(path, privacy: .public): \(bodyString, privacy: .private)"
        )
        // A proxy in front of the homeserver (e.g. Cloudflare) rejects
        // oversized bodies with a bare 413 and an HTML page.
        if status == 409 {
            return .conflict(code: nil, message: nil)
        }
        if status == 413 {
            return .serverError(
                code: "M_TOO_LARGE",
                message: "The server rejected the request because it is too large.",
                retryAfter: nil)
        }
        return .unexpectedStatus(status, body: bodyString)
    }

    /// Human-readable decoding failure: which key was missing/mismatched,
    /// where in the JSON tree, and why. Replaces the opaque
    /// `error.localizedDescription` ("The data couldn't be read...").
    private static func decodeDetail(_ error: any Error) -> String {
        guard let decodingError = error as? DecodingError else {
            return error.localizedDescription
        }
        switch decodingError {
        case .keyNotFound(let key, let context):
            return "missing key '\(key.stringValue)' at \(codingPath(context.codingPath))"
        case .valueNotFound(let type, let context):
            return "missing value of type \(type) at \(codingPath(context.codingPath))"
        case .typeMismatch(let type, let context):
            return
                "type mismatch (expected \(type)) at \(codingPath(context.codingPath)): \(context.debugDescription)"
        case .dataCorrupted(let context):
            return
                "corrupt data at \(codingPath(context.codingPath)): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    /// Render a `codingPath` as `$.rooms.join.<room>.timeline`.
    private static func codingPath(_ path: [any CodingKey]) -> String {
        if path.isEmpty { return "$" }
        return "$" + path.map { key in
            if let index = key.intValue { return "[\(index)]" }
            return ".\(key.stringValue)"
        }.joined()
    }

    /// Request headers for trace logs with the bearer token masked.
    private static func redactedHeaders(_ headers: HTTPHeaders) -> String {
        headers.map { name, value in
            "\(name): \(name.lowercased() == "authorization" ? "<redacted>" : value)"
        }.joined(separator: ", ")
    }

    /// Truncated body preview for logs/errors with secrets masked.
    /// Never throws — falls back to a byte count for non-JSON bodies.
    /// A `nil` limit renders the full body (debug wire logs); error paths
    /// pass `maxLogBytes`.
    private static func redactedPreview(_ data: Data, limit: Int?) -> String {
        guard !data.isEmpty else { return "<empty>" }
        guard
            let json = try? JSONSerialization.jsonObject(with: data),
            let redacted = redact(json)
        else {
            if let limit {
                let text = String(data: data.prefix(limit), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return text ?? "<\(data.count) non-UTF8 bytes>"
            }
            if let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty
            {
                return text
            }
            return "<\(data.count) non-UTF8 bytes>"
        }
        guard
            let preview = try? JSONSerialization.data(
                withJSONObject: redacted, options: [.sortedKeys])
        else { return "<\(data.count) bytes>" }
        if let limit, preview.count > limit {
            let text = String(data: preview.prefix(limit), encoding: .utf8) ?? ""
            return text + "… (\(data.count) bytes total)"
        }
        return String(data: preview, encoding: .utf8) ?? "<\(data.count) bytes>"
    }

    /// Recursively replace sensitive values with `<redacted>`.
    private static func redact(_ value: Any) -> Any? {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (key, nested) in dict {
                if sensitiveKeys.contains(key.lowercased()) {
                    out[key] = "<redacted>"
                } else {
                    out[key] = redact(nested) ?? NSNull()
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map { redact($0) ?? NSNull() }
        }
        return value
    }

    private func mapErrorBody(_ body: MatrixErrorBody, status: Int) -> MatrixError {
        let retryAfter: Duration? = body.retryAfterMs.map {
            .milliseconds($0)
        }
        switch (status, body.errcode) {
        case (429, _):
            return .rateLimited(retryAfter: retryAfter)
        case (409, _):
            return .conflict(code: body.errcode, message: body.error)
        case (401, "M_UNKNOWN_TOKEN"), (403, "M_UNKNOWN_TOKEN"):
            return .unknownToken(softLogout: body.softLogout)
        default:
            return .serverError(code: body.errcode, message: body.error, retryAfter: retryAfter)
        }
    }
}

/// An `AsyncSequence` of `ByteBuffer` chunks reporting production
/// progress. `AsyncHTTPClient` pulls buffers as the channel drains, so
/// per-chunk callbacks track the upload with chunk granularity
/// (production trails socket writes by at most one chunk).
private struct UploadProgressSequence: AsyncSequence, Sendable {
    typealias Element = ByteBuffer

    /// Bytes per chunk: smooth progress without per-byte overhead.
    private static let chunkSize = 64 * 1024

    let data: Data
    let onProgress: @Sendable (Double) -> Void

    struct AsyncIterator: AsyncIteratorProtocol {
        let data: Data
        let total: Int
        let onProgress: @Sendable (Double) -> Void
        var offset = 0

        mutating func next() async throws -> ByteBuffer? {
            guard offset < total else { return nil }
            let end = Swift.min(offset + UploadProgressSequence.chunkSize, total)
            let buffer = ByteBuffer(bytes: data[offset..<end])
            offset = end
            onProgress(Double(offset) / Double(total))
            return buffer
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(data: data, total: data.count, onProgress: onProgress)
    }
}

/// What a token refresher did, reported to the transport so it can
/// pick between retrying the request, waiting out a transient failure,
/// and failing fast. Wired by `MatrixClient` to `auth.refresh`.
public enum TokenRefreshOutcome: Sendable {
    /// A rotation landed; the payload is the current access token.
    case refreshed(String)
    /// The refresh token was rejected — the session is dead
    /// server-side. Retrying or waiting cannot help.
    case rejected
    /// The refresh could not complete (e.g. a network failure); a
    /// later attempt may succeed.
    case transient
}

/// The transport's token refresher: consulted when a homeserver API
/// call fails with an unknown/expired token.
public typealias TokenRefresher = @Sendable () async -> TokenRefreshOutcome

/// Decodes `{}`. Used for endpoints with empty JSON responses.
public struct EmptyResponse: Hashable, Sendable, Codable {
    public init() {}
}
