import Foundation
import MatrixKitCrypto
import Observation
import os

/// Top-level Matrix client: SwiftUI-ready facade over the actor layer.
///
/// Holds every API-namespace client plus the session. Long-lived
/// `@Observable` state (`isAuthenticated`, `syncStatus`) drives views;
/// room state persists through an attached `SyncDeltaSink` (typically
/// the normalized SwiftData store), and SwiftUI reads it via `@Query`.
/// All network and state mutation happens in the underlying actors.
@Observable @MainActor
public final class MatrixClient {
    /// The homeserver this client talks to (e.g. `https://matrix.org`).
    public let homeserver: URL
    /// True after a successful `login`/`restore`, false after `logout`.
    /// Drives logged-in vs. logged-out UI.
    public private(set) var isAuthenticated: Bool
    /// The logged-in user's fully-qualified MXID (reconciled via `whoAmI`
    /// at login). Nil when logged out.
    public private(set) var userId: UserId?
    /// The session's device ID, if known.
    public private(set) var deviceId: DeviceId?
    /// Long-poll lifecycle state (`.idle`, `.syncing`, `.failed(…)`).
    public private(set) var syncStatus: SyncStatus
    /// Sliding sync lifecycle state. Independent of `syncStatus`.
    public private(set) var slidingSyncStatus: SyncStatus
    /// Versions and unstable flags from `GET /versions`, captured at
    /// login/restore. Nil when the fetch failed — feature checks treat
    /// unknown as supported (optimistic), preserving today's behavior.
    public private(set) var serverVersions: ServerVersions?

    // MARK: - Actor layer (public for advanced use)

    /// Raw HTTP layer. Prefer the namespace clients below; reach for this
    /// only for endpoints MatrixKit doesn't wrap yet.
    public let transport: MatrixTransport
    /// Tokens, device, and user IDs for this session.
    public let session: Session
    /// Login, refresh, logout, and server discovery.
    public let auth: AuthClient
    /// Long-poll loop and delta application.
    public let sync: SyncClient
    /// Sliding sync loop (MSC4186) and delta application. Opt-in via
    /// `startSlidingSync`; shares the delta sinks with `sync` but keeps
    /// its own `pos` cursor.
    public let slidingSync: SlidingSyncClient
    /// Room membership and directory operations.
    public let rooms: RoomClient
    /// Room state, typing, and receipts.
    public let roomState: RoomStateClient
    /// Space hierarchy, children management, and parent lookup.
    public let spaces: SpacesClient
    /// Per-user and per-room account data (read markers, ignore list, …).
    public let accountData: AccountDataClient
    /// Sending, redacting, reacting, and paginating messages.
    public let messages: MessageClient
    /// Scheduling and managing delayed events (MSC4140).
    public let delayedEvents: DelayedEventsClient
    /// Full-text message search.
    public let search: SearchClient
    /// MXC upload/download and authenticated `mxc://` URLs.
    public let media: MediaClient
    /// Display names and avatars.
    public let profile: ProfileClient
    /// Pushers and push-rule management.
    public let push: PushClient
    /// High-level notification settings over push rules.
    public let notifications: NotificationSettings
    /// Device/cross-signing key upload, query, and signatures.
    public let keys: KeyClient
    /// Cross-signing identity lifecycle (generate/upload/sign devices).
    public let crossSigning: CrossSigning
    /// Send-to-device messaging (verification flows).
    public let toDevice: ToDeviceClient
    /// Olm end-to-end encryption for to-device messages (unconfigured
    /// until `configure` with the device identity; see `OlmConnector`).
    public let olm: OlmConnector
    /// Cross-signing secret sharing (request/receive/persist private halves).
    public let secrets: SecretShare
    /// 4S secret storage: unlock with a recovery key or passphrase, then
    /// decrypt named secrets (cross-signing keys, backup key).
    public let secretStorage: SecretStorage
    /// Megolm room encryption (outbound sessions, key sharing, inbound
    /// decrypt). Dormant until `configureEncryption()`; see `RoomCrypto`.
    public let roomCrypto: RoomCrypto
    /// Server-side key backup (version management, upload, restore).
    public let backup: KeyBackup
    /// Verification flows (request monitoring, SAS sessions).
    public let verifications: VerificationMonitor
    /// Whether this session is cross-signing verified. See
    /// `refreshVerificationState()`.
    public private(set) var isSessionVerified: Bool
    /// Whether the verification state was checked at least once.
    /// Gates UI that hides on `!isSessionVerified` (which reads false
    /// before the first check).
    public private(set) var hasCheckedVerificationState: Bool

    // MARK: - Observable conveniences

    /// The app-provided secret store (Olm sessions, megolm sessions,
    /// cross-signing backup, device identities). Retained so logout
    /// wipes the same backend login wrote to.
    private let keystore: (any KeyStore)?
    private var syncTask: Task<Void, Never>?
    private var slidingSyncTask: Task<Void, Never>?
    private var markerHealingTask: Task<Void, Never>?
    private var markerHealingRequested = false
    /// Monotonic start/stop generation for the classic sync loop.
    /// Ending a loop finishes its delta stream asynchronously
    /// (cancelled long-poll → finished streams → consumer epilogue), so
    /// a superseded generation's epilogue can land after a newer loop is
    /// already running; the captured-generation checks in
    /// `startSync`/`stopSync` keep it from resetting that loop's status
    /// and task handle.
    private var syncGeneration = 0
    /// Same guard for the sliding sync loop.
    private var slidingSyncGeneration = 0
    /// Live `deltas()` subscribers. Yielded every sync delta; never
    /// finished (subscribers survive sync restarts) or removed (the client
    /// lives for the session). Mirrors `VerificationMonitor.events()`.
    private var deltaContinuations: [AsyncStream<SyncDelta>.Continuation] = []
    /// Live decrypted to-device subscribers. Yielded every sync batch that
    /// produced Olm-decrypted inner events; never finished (subscribers
    /// survive sync restarts) or removed (the client lives for the
    /// session). Follows the `deltas()` pattern; consumed by MatrixRTC
    /// for `io.element.call.encryption_keys`.
    private var decryptedToDeviceContinuations: [AsyncStream<[BasicEvent]>.Continuation] = []
    private var backupUploadTask: Task<Void, Never>?
    private var backupUploadRequested = false
    /// Backup versions found trustworthy this launch (see
    /// `isBackupTrusted`). Only positive results are kept: verification
    /// state can change.
    private var trustedBackupVersions: Set<String> = []
    /// Decryptor for stored ciphertext, armed by `configureEncryption()`.
    private var timelineDecryptor:
        (@Sendable (MessageEvent, RoomId) async -> MessageEvent?)?

    init(homeserver: URL, session: Session, transport: MatrixTransport, keystore: (any KeyStore)? = nil, serverVersions: ServerVersions? = nil) async {
        self.homeserver = homeserver
        self.session = session
        self.transport = transport
        self.serverVersions = serverVersions
        self.keystore = keystore
        let connection = SyncConnection(transport: transport, session: session)
        self.auth = AuthClient(transport: transport, session: session)
        await transport.setTokenRefresher({ [auth, session] in
            do {
                try await auth.refresh()
            } catch MatrixError.unknownToken {
                // The refresh token is rejected: the session is dead
                // server-side, so callers fail fast instead of waiting.
                return .rejected
            } catch {
                return .transient
            }
            let token = await session.accessToken
            return token.isEmpty ? .rejected : .refreshed(token)
        })
        self.sync = SyncClient(connection: connection, session: session)
        self.slidingSync = SlidingSyncClient(
            transport: transport, session: session)
        self.rooms = RoomClient(transport: transport, session: session)
        self.roomState = RoomStateClient(transport: transport, session: session)
        self.spaces = SpacesClient(transport: transport, session: session)
        self.accountData = AccountDataClient(transport: transport, session: session)
        self.messages = MessageClient(transport: transport, session: session)
        self.delayedEvents = DelayedEventsClient(transport: transport, session: session)
        self.search = SearchClient(transport: transport, session: session)
        self.media = MediaClient(transport: transport, session: session)
        self.profile = ProfileClient(transport: transport, session: session)
        self.push = PushClient(transport: transport, session: session)
        self.notifications = NotificationSettings(push: push)
        self.keys = KeyClient(transport: transport, session: session)
        self.crossSigning = CrossSigning(transport: transport, session: session)
        self.toDevice = ToDeviceClient(transport: transport, session: session)
        // Olm and room crypto log to unified logging (`MatrixKitLog.crypto`).
        self.olm = OlmConnector(
            keys: self.keys, sender: self.toDevice,
            keystore: keystore)
        self.secrets = SecretShare(
            sender: self.toDevice, session: session,
            crossSigning: self.crossSigning,
            store: CrossSigningStore(keystore: keystore),
            backupKeyStore: BackupKeyStore(keystore: keystore),
            olm: self.olm)
        self.secretStorage = SecretStorage(accountData: self.accountData)
        self.roomCrypto = RoomCrypto(
            sharer: self.olm, sender: self.messages, keystore: keystore)
        self.backup = KeyBackup(transport: transport, session: session)
        self.verifications = VerificationMonitor(
            toDevice: self.toDevice, olm: self.olm, session: session, keys: self.keys)
        self.isSessionVerified = false
        self.hasCheckedVerificationState = false
        self.isAuthenticated = await session.isValid
        self.userId = await session.isValid ? session.userId : nil
        self.deviceId = await session.isValid ? session.deviceId : nil
        self.syncStatus = .idle
        self.slidingSyncStatus = .idle
    }

    // MARK: - Factories

    /// Whether a sliding sync attempt may proceed: true when versions are
    /// unknown (optimistic — preserves behavior on fetch failure) or the
    /// server advertises simplified sliding sync.
    public var canUseSlidingSync: Bool {
        guard let serverVersions else { return true }
        return serverVersions.hasUnstableFeature(UnstableFeature.simplifiedSlidingSync)
    }

    /// Refetch `GET /versions` and adopt the result, so features a server
    /// enables while the app runs (new `unstable_features`, a new spec
    /// version) are seen without restoring the session. Keeps the previous
    /// value when the fetch fails. Returns the current value.
    @discardableResult
    public func refreshServerVersions() async -> ServerVersions? {
        if let fresh = await Self.fetchServerVersions(transport: transport, session: session) {
            serverVersions = fresh
        }
        return serverVersions
    }

    /// Fetch `GET /versions` best-effort (nil on any failure). Callers use
    /// the authenticated session so per-user unstable features are included.
    private static func fetchServerVersions(
        transport: MatrixTransport, session: Session
    ) async -> ServerVersions? {
        try? await AuthClient(transport: transport, session: session).serverVersions()
    }

    /// Wire an authenticated session into a client (whoami reconciliation
    /// + store setup). Shared by all `login*` factories.
    private static func adoptSession(
        homeserver: URL, session: Session, transport: MatrixTransport,
        keystore: (any KeyStore)? = nil
    ) async throws -> MatrixClient {
        let auth = AuthClient(transport: transport, session: session)
        // Re-read the session the server assigned (user ID may be qualified
        // differently, e.g. fully-qualified MXID).
        let whoami = try await auth.whoAmI()
        // The session's login-time IDs may be empty or unqualified;
        // adopt the server-assigned ones so key upload and signing
        // use the authenticated identity.
        await session.updateIDs(userId: whoami.userId, deviceId: whoami.deviceId)
        let client = await MatrixClient(
            homeserver: homeserver, session: session, transport: transport,
            keystore: keystore,
            serverVersions: await fetchServerVersions(
                transport: transport, session: session))
        client.userId = whoami.userId
        if let deviceId = whoami.deviceId {
            client.deviceId = deviceId
        }
        client.isAuthenticated = true
        // The caller owns the persistent store (if any): set its local
        // user from `client.userId` so receipts and own-message
        // detection work.
        return client
    }

    /// Log in with a password and return a wired-up client.
    ///
    /// The homeserver URL is resolved through `.well-known/matrix/client`
    /// discovery first (falls back to the declared URL on any failure).
    public static func login(
        homeserver: URL,
        user: String,
        password: String,
        deviceDisplayName: String? = nil,
        keystore: (any KeyStore)? = nil,
        transportConfiguration: MatrixTransport.Configuration = .init()
    ) async throws -> MatrixClient {
        let homeserver = await MatrixTransport.resolveHomeserver(
            declared: homeserver, configuration: transportConfiguration)
        let transport = MatrixTransport(
            homeserver: homeserver, configuration: transportConfiguration)
        do {
            let session = Session(
                homeserver: homeserver,
                userId: UserId(unchecked: ""),
                deviceId: DeviceId(""),
                accessToken: ""
            )
            let auth = AuthClient(transport: transport, session: session)
            try await auth.login(
                user: user, password: password,
                initialDeviceDisplayName: deviceDisplayName
            )
            return try await adoptSession(
                homeserver: homeserver, session: session, transport: transport,
                keystore: keystore)
        } catch {
            // Don't leak the owned HTTP client (its deinit traps if not shut down).
            try? await transport.shutdown()
            throw error
        }
    }

    /// Log in via the OIDC device flow (MSC3861, headless/CLI-friendly).
    /// `onUserCode` receives `(userCode, verificationURL, expiresInSeconds)`
    /// for display; polling starts once it returns. Throws
    /// `M_OIDC_UNSUPPORTED` on servers without OIDC or device flow.
    /// The homeserver URL is resolved through `.well-known/matrix/client`
    /// discovery first (falls back to the declared URL on any failure).
    public static func loginViaOIDC(
        homeserver: URL,
        clientName: String = "MatrixKit",
        clientURI: String? = nil,
        logoURI: String? = nil,
        redirectURIs: [String] = ["http://localhost/"],
        onUserCode: @Sendable @escaping (String, String, Int) async -> Void,
        keystore: (any KeyStore)? = nil,
        transportConfiguration: MatrixTransport.Configuration = .init()
    ) async throws -> MatrixClient {
        let homeserver = await MatrixTransport.resolveHomeserver(
            declared: homeserver, configuration: transportConfiguration)
        let transport = MatrixTransport(
            homeserver: homeserver, configuration: transportConfiguration)
        do {
            let session = Session(
                homeserver: homeserver,
                userId: UserId(unchecked: ""),
                deviceId: DeviceId(""),
                accessToken: ""
            )
            let auth = AuthClient(transport: transport, session: session)
            try await auth.loginViaOIDCDevice(
                clientName: clientName, clientURI: clientURI, logoURI: logoURI,
                redirectURIs: redirectURIs, onUserCode: onUserCode)
            return try await adoptSession(
                homeserver: homeserver, session: session, transport: transport,
                keystore: keystore)
        } catch {
            try? await transport.shutdown()
            throw error
        }
    }

    /// Pending browser-based OIDC login. Open `authorizationURL`, have the
    /// user authenticate, then pass the redirected `code` + `state` to
    /// `completeOIDCBrowserLogin`. Created by `prepareOIDCBrowserLogin`.
    public struct OIDCAuthorization: Sendable {
        /// URL to open in a browser (`ASWebAuthenticationSession`, etc.).
        public let authorizationURL: URL
        /// CSRF token echoed back on the redirect; validated on completion.
        public let state: String
        let codeVerifier: String
        let clientId: String
        let metadata: AuthMetadata
        let redirectURI: String
        let transport: MatrixTransport
        let session: Session
    }

    /// Start a browser-based OIDC login (native apps). Returns the pending
    /// authorization; the caller opens the URL and completes via
    /// `completeOIDCBrowserLogin`. The transport is owned by the pending
    /// authorization (shut down automatically on failure).
    /// The homeserver URL is resolved through `.well-known/matrix/client`
    /// discovery first (falls back to the declared URL on any failure).
    public static func prepareOIDCBrowserLogin(
        homeserver: URL,
        clientName: String = "MatrixKit",
        clientURI: String? = nil,
        logoURI: String? = nil,
        redirectURI: String,
        transportConfiguration: MatrixTransport.Configuration = .init()
    ) async throws -> OIDCAuthorization {
        let homeserver = await MatrixTransport.resolveHomeserver(
            declared: homeserver, configuration: transportConfiguration)
        let transport = MatrixTransport(
            homeserver: homeserver, configuration: transportConfiguration)
        do {
            let oidc = OIDCClient(transport: transport)
            guard let metadata = try await oidc.discover() else {
                throw MatrixError.serverError(
                    code: "M_OIDC_UNSUPPORTED",
                    message: "Homeserver does not advertise OIDC auth metadata",
                    retryAfter: nil
                )
            }
            let clientId = try await oidc.register(
                metadata: metadata, clientName: clientName, clientURI: clientURI,
                logoURI: logoURI, redirectURIs: [redirectURI])
            let deviceId = OIDCClient.makeDeviceID()
            let (url, state, verifier) = try OIDCClient.authorizationURL(
                metadata: metadata, clientId: clientId,
                redirectURI: redirectURI, deviceId: deviceId)
            let session = Session(
                homeserver: homeserver,
                userId: UserId(unchecked: ""),
                deviceId: DeviceId(deviceId),
                accessToken: ""
            )
            return OIDCAuthorization(
                authorizationURL: url, state: state, codeVerifier: verifier,
                clientId: clientId, metadata: metadata,
                redirectURI: redirectURI, transport: transport,
                session: session)
        } catch {
            try? await transport.shutdown()
            throw error
        }
    }

    /// Finish a browser-based OIDC login after the redirect. Validates
    /// `state`, exchanges the code, and returns a wired-up client.
    public static func completeOIDCBrowserLogin(
        _ authorization: OIDCAuthorization,
        code: String,
        state: String,
        keystore: (any KeyStore)? = nil
    ) async throws -> MatrixClient {
        guard state == authorization.state else {
            try? await authorization.transport.shutdown()
            throw MatrixError.serverError(
                code: "M_OIDC_STATE_MISMATCH",
                message: "OIDC redirect state does not match the request",
                retryAfter: nil
            )
        }
        do {
            let oidc = OIDCClient(transport: authorization.transport)
            let tokens = try await oidc.exchangeCode(
                metadata: authorization.metadata,
                clientId: authorization.clientId, code: code,
                verifier: authorization.codeVerifier,
                redirectURI: authorization.redirectURI)
            await authorization.session.update(
                accessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                expiresInMs: tokens.expiresIn.map { $0 * 1000 })
            await authorization.session.updateOIDC(
                clientId: authorization.clientId,
                tokenEndpoint: authorization.metadata.tokenEndpoint)
            return try await adoptSession(
                homeserver: authorization.session.homeserver,
                session: authorization.session,
                transport: authorization.transport,
                keystore: keystore)
        } catch {
            try? await authorization.transport.shutdown()
            throw error
        }
    }

    /// Restore a client from existing tokens (e.g. Keychain).
    /// The homeserver URL is resolved through `.well-known/matrix/client`
    /// discovery first (falls back to the declared URL on any failure).
    /// Pass `expiresAt` from the persisted credentials snapshot so token
    /// refreshes can be scheduled from the token's real remaining
    /// lifetime instead of a default cadence.
    public static func restore(
        homeserver: URL,
        userId: UserId,
        deviceId: DeviceId,
        accessToken: String,
        refreshToken: String? = nil,
        oidcClientId: String? = nil,
        oidcTokenEndpoint: String? = nil,
        expiresAt: Date? = nil,
        keystore: (any KeyStore)? = nil,
        transportConfiguration: MatrixTransport.Configuration = .init()
    ) async -> MatrixClient {
        let homeserver = await MatrixTransport.resolveHomeserver(
            declared: homeserver, configuration: transportConfiguration)
        let transport = MatrixTransport(
            homeserver: homeserver, configuration: transportConfiguration)
        let session = Session(
            homeserver: homeserver,
            userId: userId,
            deviceId: deviceId,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt
        )
        if let oidcClientId, let oidcTokenEndpoint {
            await session.updateOIDC(clientId: oidcClientId, tokenEndpoint: oidcTokenEndpoint)
        }
        let versions = await fetchServerVersions(transport: transport, session: session)
        return await MatrixClient(homeserver: homeserver, session: session, transport: transport, keystore: keystore, serverVersions: versions)
    }

    /// Reconcile the in-memory identity with the server (`GET /account/whoami`),
    /// adopting the server-assigned user/device IDs. Call after `restore(...)`
    /// so a restored session matches login-time identity; without it, a stored
    /// MXID that differs from the server-assigned one breaks own-message
    /// detection (`sender == localUserId`). Propagate the IDs to the
    /// persistent store as well (see `adoptSession`).
    public func reconcileIdentity() async throws(MatrixError) {
        let whoami = try await auth.whoAmI()
        await session.updateIDs(userId: whoami.userId, deviceId: whoami.deviceId)
        userId = whoami.userId
        if let deviceId = whoami.deviceId {
            self.deviceId = deviceId
        }
        isAuthenticated = true
    }

    // MARK: - Auth

    /// Log out (server-side token invalidation + local reset).
    /// OIDC sessions revoke via their revocation endpoint; legacy sessions
    /// use `POST /logout`.
    public func logout() async throws {
        await stopSync()
        if await session.isOIDC {
            try await auth.logoutOIDC()
        } else {
            try await auth.logout()
        }
        isAuthenticated = false
        userId = nil
        deviceId = nil
    }

    /// Delete all local crypto material for the current device: persisted
    /// Olm sessions + one-time keys, megolm sessions, the cross-signing
    /// store entry (plus any legacy backup file), and this device's
    /// identity entry — all in the injected `KeyStore` when one was provided.
    /// Call BEFORE `logout()` (which clears the user ID this
    /// needs). Best-effort — every step ignores errors so one failure
    /// can't trap sign-out.
    public func deleteLocalCryptoMaterial() async {
        backupUploadTask?.cancel()
        backupUploadTask = nil
        await olm.deletePersistedState()
        await roomCrypto.deletePersistedSessions()
        await secrets.cacheBackupKey(nil)
        guard let userId, let deviceId else { return }
        try? await CrossSigningStore(keystore: keystore).delete(userId: userId)
        try? await DeviceIdentityStore(keystore: keystore).delete(
            userId: userId, deviceId: deviceId)
    }

    // MARK: - Sync

    /// Start the sync loop. Deltas stream to subscribers and sinks.
    public func startSync(filter: SyncFilter? = nil) async throws {
        guard syncTask == nil else { return }
        syncGeneration &+= 1
        let generation = syncGeneration
        syncStatus = .syncing
        do {
            let stream = try await sync.start(filter: filter)
            syncTask = Task { [weak self] in
                guard let self else { return }
                for await delta in stream {
                    self.notifyDelta(delta)
                    // New fully-read IDs arrive via room account data;
                    // heal their timestamps without delaying live deltas.
                    if delta.joined.values.contains(where: { !$0.accountData.isEmpty }) {
                        self.scheduleReadMarkerResolution()
                    }
                }
                // A superseding start/stop took over the state; this
                // stream ending is old teardown catching up, not the
                // current loop dying.
                guard self.syncGeneration == generation else { return }
                self.syncStatus = .idle
                self.syncTask = nil
            }
        } catch {
            syncStatus = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Stop the sync loop.
    public func stopSync() async {
        // Invalidate the running consumer's epilogue before releasing
        // its handle: its stream unwinds asynchronously, after a caller
        // may already have started a replacement loop.
        syncGeneration &+= 1
        let generation = syncGeneration
        syncTask?.cancel()
        syncTask = nil
        await sync.stop()
        // A start that interleaved across the await owns the status now.
        guard syncGeneration == generation else { return }
        if case .syncing = syncStatus {
            syncStatus = .idle
        }
    }

    /// Register a sync-delta consumer on both engines. Deltas reach
    /// sinks fully decrypted; sink failures never break sync.
    /// The caller owns the sink's lifecycle (e.g. its local user).
    public func addDeltaSink(_ sink: any SyncDeltaSink) async {
        await sync.addDeltaSink(sink)
        await slidingSync.addDeltaSink(sink)
    }

    /// Drop all extra delta consumers from both engines.
    public func clearDeltaSinks() async {
        await sync.clearDeltaSinks()
        await slidingSync.clearDeltaSinks()
    }

    /// Store for out-of-window read-marker healing. Nil by default:
    /// the pass is then a no-op. Set to the persistent store (which
    /// implements `MarkerHealingStore`) to heal its markers.
    private var markerHealer: (any MarkerHealingStore)?

    /// Set the marker-healing store. The caller owns its lifecycle.
    public func setMarkerHealer(_ healer: (any MarkerHealingStore)?) {
        markerHealer = healer
    }

    /// Store for ciphertext refresh over late-arriving keys. Nil by
    /// default: decryption retry is then a no-op.
    private var ciphertextStore: (any CiphertextStore)?

    /// Set the ciphertext store. The caller owns its lifecycle.
    public func setCiphertextStore(_ store: (any CiphertextStore)?) {
        ciphertextStore = store
    }

    /// Set the local-state provider for room permissions, `spaces`, and
    /// `search` enrichment. Nil (the default) serves everything from the network.
    public func setRoomStateProvider(_ provider: (any RoomStateProvider)?) async {
        await rooms.setRoomStateProvider(provider)
        await spaces.setProvider(provider)
        await search.setProvider(provider)
    }

    /// Subscribe to live sync deltas (e.g. for local message
    /// notifications). The stream stays open across sync restarts and ends
    /// on cancellation. Follows the `VerificationMonitor.events()` pattern.
    public func deltas() -> AsyncStream<SyncDelta> {
        let (stream, continuation) = AsyncStream<SyncDelta>.makeStream()
        deltaContinuations.append(continuation)
        return stream
    }

    private func notifyDelta(_ delta: SyncDelta) {
        for continuation in deltaContinuations {
            continuation.yield(delta)
        }
    }

    /// Subscribe to Olm-decrypted to-device inner events (e.g. for
    /// MatrixRTC call key exchange). Batches arrive per sync round-trip;
    /// the stream stays open across sync restarts and ends on
    /// cancellation. Follows the `deltas()` pattern.
    public func decryptedToDevice() -> AsyncStream<[BasicEvent]> {
        let (stream, continuation) = AsyncStream<[BasicEvent]>.makeStream()
        decryptedToDeviceContinuations.append(continuation)
        return stream
    }

    /// Single sync round-trip (initial sync / catch-up).
    public func syncOnce(filter: SyncFilter? = nil) async throws {
        try await sync.syncOnce(filter: filter)
        await resolveReadMarkers()
    }

    /// Resolve fully-read marker timestamps the sync window couldn't:
    /// one `GET /rooms/{id}/event/{fullyRead}` per room the healing
    /// store reports, adopting each fetched timestamp. Without this,
    /// such rooms count unread from the often-stale receipt
    /// timestamp — and history pagination widens the phantom.
    /// No-op unless `setMarkerHealer` was called.
    public func resolveReadMarkers() async {
        guard let markerHealer else { return }
        guard let markers = try? await markerHealer.markersNeedingResolution()
        else { return }
        for (roomId, marker) in markers {
            guard !Task.isCancelled else { return }
            guard let event = try? await messages.event(roomId, marker)
            else { continue }
            try? await markerHealer.adoptResolvedMarkerTs(
                marker, roomId: roomId, ts: event.originServerTs)
        }
    }

    /// Keep network-based marker healing off the live delta delivery path.
    /// Coalesce further requests while a pass is in flight.
    private func scheduleReadMarkerResolution() {
        guard markerHealer != nil else { return }
        markerHealingRequested = true
        guard markerHealingTask == nil else { return }
        markerHealingTask = Task { [weak self] in
            guard let self else { return }
            while self.markerHealingRequested {
                self.markerHealingRequested = false
                await self.resolveReadMarkers()
            }
            self.markerHealingTask = nil
        }
    }

    /// Start the sliding sync loop. Runs independently of `startSync`;
    /// E2EE/to-device extensions ride along whenever crypto hooks are
    /// installed, so the sliding path delivers keys and decrypts
    /// timelines the same way the v3 loop does.
    /// No-ops (with a warning) when the server is known not to advertise
    /// simplified sliding sync; unknown versions proceed optimistically.
    public func startSlidingSync(
        lists: [String: SlidingSyncList] = SlidingSyncClient.defaultLists,
        subscriptions: [RoomId: SlidingSyncRoomSubscription] = [:]
    ) async throws {
        guard slidingSyncTask == nil else { return }
        guard canUseSlidingSync else {
            MatrixKitLog.slidingSync.warning(
                "Sliding sync unsupported: server versions do not advertise \(UnstableFeature.simplifiedSlidingSync, privacy: .public)"
            )
            return
        }
        slidingSyncGeneration &+= 1
        let generation = slidingSyncGeneration
        slidingSyncStatus = .syncing
        do {
            let stream = try await slidingSync.start(lists: lists, subscriptions: subscriptions)
            slidingSyncTask = Task { [weak self] in
                guard let self else { return }
                for await delta in stream {
                    self.notifyDelta(delta)
                    if delta.joined.values.contains(where: { !$0.accountData.isEmpty }) {
                        self.scheduleReadMarkerResolution()
                    }
                }
                // A superseding start/stop took over the state; this
                // stream ending is old teardown catching up, not the
                // current loop dying.
                guard self.slidingSyncGeneration == generation else { return }
                self.slidingSyncStatus = .idle
                self.slidingSyncTask = nil
            }
        } catch {
            slidingSyncStatus = .failed(error.localizedDescription)
            throw error
        }
    }

    /// Stop the sliding sync loop.
    public func stopSlidingSync() async {
        // See `stopSync` for the generation-guard rationale.
        slidingSyncGeneration &+= 1
        let generation = slidingSyncGeneration
        slidingSyncTask?.cancel()
        slidingSyncTask = nil
        await slidingSync.stop()
        guard slidingSyncGeneration == generation else { return }
        if case .syncing = slidingSyncStatus {
            slidingSyncStatus = .idle
        }
    }

    /// Single sliding sync round-trip, applied to the sinks. Same
    /// support gate as `startSlidingSync` (no-op when known-unsupported).
    public func slidingSyncOnce(
        lists: [String: SlidingSyncList]? = nil,
        subscriptions: [RoomId: SlidingSyncRoomSubscription]? = nil
    ) async throws {
        guard canUseSlidingSync else { return }
        try await slidingSync.syncOnce(lists: lists, subscriptions: subscriptions)
        await resolveReadMarkers()
    }

    // MARK: - Encryption

    /// Enable Megolm room encryption: restore persisted inbound sessions
    /// and install the sync hooks that route `m.room_key` to-device
    /// events into `roomCrypto`, decrypt timelines, and invalidate stale
    /// device caches. Also arms the `m.room_key_request` cycle (request
    /// unknown sessions, serve peer requests) and OTK pool refills.
    /// Requires `olm.configure(…)` first.
    public func configureEncryption() async {
        await roomCrypto.restore()
        await roomCrypto.setLocalUserId(userId)
        let olm = self.olm
        let roomCrypto = self.roomCrypto
        // Unknown sessions fire when their cooldown allows (throttled
        // in `RoomCrypto`): recover via backup fetch plus a key request
        // to the sender. Recovery runs on the main actor; this
        // sendable entry hops there so sync-time sightings stay
        // fire-and-forget.
        let recover: @Sendable (RoomCrypto.UnknownSession) -> Void = { unknown in
            Task { await self.recoverSession(unknown) }
        }
        await roomCrypto.setUnknownSessionHandler({ [recover] unknown in
            recover(unknown)
        })
        let roomState = self.roomState
        await roomCrypto.setRotationPolicyProvider { roomId in
            guard let content = try? await roomState.getStateEvent(
                roomId, type: EventType.roomEncryption.rawValue)
            else { return nil }
            return RoomCrypto.RotationPolicy(content: content)
        }
        await roomCrypto.setSessionsChangedHandler { [weak self] in
            Task { @MainActor in self?.scheduleBackupUpload() }
        }
        scheduleBackupUpload()
        let hooks = SyncCryptoHooks(
            handleToDevice: { events in
                await self.routeToDeviceEvents(events)
            },
            decryptRoomEvent: { event, roomId in
                await roomCrypto.decryptRoomEvent(event, in: roomId)
            },
            handleDeviceLists: { changed, left in
                for user in changed + left {
                    await olm.invalidateDevices(for: user)
                }
            },
            handleKeyCounts: { [olm] count in
                do {
                    try await olm.maintainKeys(serverCount: count)
                } catch {
                    MatrixKitLog.crypto.warning(
                        "RoomCrypto OTK refill failed error=\(error, privacy: .public)"
                    )
                }
            }
        )
        await sync.setCryptoHooks(hooks)
        await slidingSync.setCryptoHooks(hooks)
        timelineDecryptor = hooks.decryptRoomEvent
    }

    /// Recover one undecryptable session sighting: try a targeted key
    /// backup fetch first (silent, once per session per launch), then
    /// ask the sender for the key. Backup misses fall through to the
    /// key request; both paths are throttled so pathological timelines
    /// cannot spam the server or peers.
    func recoverSession(_ unknown: RoomCrypto.UnknownSession) async {
        // Backup first: no peer traffic, and backups keep the earliest
        // state per the server merge rules. The attempt is only
        // consumed once a cached key exists, so a later 4S unlock
        // still gets its chance on the next sighting.
        if let backupKey = await secrets.backupKey(),
            await roomCrypto.claimBackupFetch(
                roomId: unknown.roomId, sessionId: unknown.sessionId)
        {
            do {
                if let version = try await backup.cachedBackupVersion(for: backupKey),
                    let session = try? await backup.downloadSession(
                        roomId: unknown.roomId, sessionId: unknown.sessionId,
                        version: version, privateKey: backupKey),
                    try await roomCrypto.importSession(
                        roomId: unknown.roomId, sessionId: unknown.sessionId,
                        export: session.export, origin: session.origin,
                        backedUpVersion: version)
                {
                    await refreshRoomDecryption(unknown.roomId)
                    MatrixKitLog.crypto.debug(
                        "RoomCrypto recovered session from backup session=\(String(unknown.sessionId.prefix(8)), privacy: .private(mask: .hash))"
                    )
                } else {
                    MatrixKitLog.crypto.debug(
                        "RoomCrypto backup fetch missed session=\(String(unknown.sessionId.prefix(8)), privacy: .private(mask: .hash))"
                    )
                }
            } catch {
                MatrixKitLog.crypto.debug(
                    "RoomCrypto backup fetch missed session=\(String(unknown.sessionId.prefix(8)), privacy: .private(mask: .hash)) error=\(error, privacy: .public)"
                )
            }
        }
        guard let deviceId else { return }
        let content = RoomCrypto.keyRequestContent(
            requestId: UUID().uuidString, deviceId: deviceId,
            roomId: unknown.roomId, sessionId: unknown.sessionId)
        do {
            let ids = try await olm.deviceIds(for: unknown.sender)
            guard !ids.isEmpty else {
                MatrixKitLog.crypto.warning(
                    "RoomCrypto key request: no devices user=\(unknown.sender.value, privacy: .private(mask: .hash))"
                )
                return
            }
            try await olm.sendEncrypted(
                eventType: RoomCrypto.keyRequestType, content: content,
                to: unknown.sender, devices: ids.map { DeviceId($0) })
            MatrixKitLog.crypto.debug(
                "RoomCrypto sent key request user=\(unknown.sender.value, privacy: .private(mask: .hash)) session=\(String(unknown.sessionId.prefix(8)), privacy: .private(mask: .hash))"
            )
        } catch {
            MatrixKitLog.crypto.warning(
                "RoomCrypto key request failed error=\(error, privacy: .public)"
            )
        }
    }

    /// Route sync to-device traffic into the crypto consumers.
    ///
    /// The verification monitor gets both the raw events and the
    /// Olm-decrypted ones: peers that cannot encrypt to us (unknown or
    /// keyless device) send verification traffic in plaintext, and
    /// `olm.decrypt` only returns `m.room.encrypted` inners. Raw
    /// `m.room.encrypted` envelopes are undecodable as verification
    /// messages, so they are safely ignored downstream.
    func routeToDeviceEvents(_ events: [BasicEvent]) async {
        let decrypted = await olm.decrypt(events)
        if !decrypted.isEmpty {
            for continuation in decryptedToDeviceContinuations {
                continuation.yield(decrypted)
            }
        }
        for event in decrypted
            where event.type == RoomCrypto.roomKeyType
                || event.type == RoomCrypto.forwardedRoomKeyType
        {
            // A newly-shared session can unlock stored ciphertext in
            // that room — re-decrypt it immediately instead of leaving
            // "Unable to decrypt" placeholders until relaunch.
            if let roomId = await roomCrypto.receiveRoomKey(event) {
                await refreshRoomDecryption(roomId)
            }
        }
        for event in decrypted where event.type == "m.secret.send" {
            if await secrets.receive(event) == .completed {
                await refreshVerificationState()
            }
        }
        for event in decrypted where event.type == RoomCrypto.keyRequestType {
            await self.serveKeyRequest(event)
        }
        await verifications.receive(events + decrypted)
    }

    /// Serve an `m.room_key_request`: share the requested session when
    /// held, and only then. Answering with the current outbound session
    /// for a different `session_id` leaves the requester undecryptable
    /// (outbound sessions are fresh per launch), so unknown sessions
    /// are ignored instead of mis-answered.
    func serveKeyRequest(_ event: BasicEvent) async {
        guard
            event.content["action"]?.stringValue != "request_cancellation",
            event.content["algorithm"]?.stringValue == RoomCrypto.megolmAlgorithm,
            let requestId = event.content["request_id"]?.stringValue,
            let requestingDevice = event.content["requesting_device_id"]?.stringValue,
            let roomString = event.content["room_id"]?.stringValue,
            let sessionId = event.content["session_id"]?.stringValue,
            let requester = event.sender
        else { return }
        let roomId = RoomId(unchecked: roomString)
        guard await roomCrypto.claimServedRequest(requestId) else { return }
        do {
            let members = try await rooms.joinedMembers(roomId)
            guard members.keys.contains(requester) else {
                MatrixKitLog.crypto.debug(
                    "RoomCrypto ignoring key request from non-member user=\(requester.value, privacy: .private(mask: .hash))"
                )
                return
            }
            guard await olm.canShareRoomKeys(
                with: DeviceId(requestingDevice), of: requester)
            else {
                MatrixKitLog.crypto.debug(
                    "RoomCrypto ignoring key request from ineligible device user=\(requester.value, privacy: .private(mask: .hash))"
                )
                return
            }
            let shared = try await roomCrypto.shareRequestedSession(
                roomId: roomId, sessionId: sessionId, to: requester,
                devices: [DeviceId(requestingDevice)])
            if shared {
                MatrixKitLog.crypto.debug(
                    "RoomCrypto served key request user=\(requester.value, privacy: .private(mask: .hash)) session=\(String(sessionId.prefix(8)), privacy: .private(mask: .hash))"
                )
            } else {
                MatrixKitLog.crypto.debug(
                    "RoomCrypto ignoring key request for unknown session user=\(requester.value, privacy: .private(mask: .hash)) session=\(String(sessionId.prefix(8)), privacy: .private(mask: .hash))"
                )
            }
        } catch {
            MatrixKitLog.crypto.warning(
                "RoomCrypto key-request serve failed error=\(error, privacy: .public)"
            )
        }
    }

    /// Recompute cross-signing verification state from our device keys.
    /// Call after login/restore and after verification flows complete.
    /// Self-heals: when keys are held locally but our device lacks a
    /// valid self-signature (e.g. secrets arrived while the sign step
    /// failed), re-signs before re-checking. Failures keep the previous
    /// state but still mark it checked.
    public func refreshVerificationState() async {
        defer {
            hasCheckedVerificationState = true
            // Trust in a key backup can hinge on this device's verification.
            if isSessionVerified { scheduleBackupUpload() }
        }
        guard let userId, let deviceId else { return }
        do {
            let queried = try await keys.queryKeys(users: [userId])
            guard let device = queried.deviceKeys[userId.value]?[deviceId.value] else {
                return
            }
            if await crossSigning.isDeviceVerified(device) {
                isSessionVerified = true
                return
            }
            if await crossSigning.hasKeys {
                _ = try? await crossSigning.signDevice(
                    userId: userId, deviceId: deviceId)
                let requeried = try await keys.queryKeys(users: [userId])
                if let fresh = requeried.deviceKeys[userId.value]?[deviceId.value] {
                    isSessionVerified = await crossSigning.isDeviceVerified(fresh)
                    return
                }
            }
            isSessionVerified = false
        } catch {
            return
        }
    }

    /// Backup and recovery state for settings UI. A missing backup reads
    /// as disabled (including when offline).
    public func encryptionStatus() async -> EncryptionStatus {
        let backupEnabled = (try? await backup.backupInfo()) != nil
        var recoveryEnabled = false
        if let userId,
            let fetched = try? await crossSigning.fetchKeys(users: [userId])
        {
            recoveryEnabled = fetched.masterKeys?[userId.value] != nil
                && fetched.selfSigningKeys?[userId.value] != nil
                && fetched.userSigningKeys?[userId.value] != nil
        }
        return EncryptionStatus(
            backupEnabled: backupEnabled, recoveryEnabled: recoveryEnabled)
    }

    /// Whether another device exists to verify against via SAS
    /// (any device other than our own). Offline reads as false.
    public func hasDevicesToVerifyAgainst() async -> Bool {
        guard let devices = try? await auth.devices() else { return false }
        return devices.contains { !$0.isCurrentDevice }
    }

    /// Recover 4S secrets with an `Es...` recovery key: unlock the
    /// default storage key, import the cross-signing private keys, and
    /// return the backup private key for the separate
    /// `restoreKeyBackup` step. Passphrase unlock is CPU-heavy by
    /// design — call `recover(withPassphrase:)` off the main actor.
    public func recover(
        withRecoveryKey key: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws(MatrixError) -> RecoveryOutcome {
        do {
            await progress?(.init(phase: .unlocking))
            let (storageKey, keyId) = try await secretStorage.unlock(recoveryKey: key)
            return try await recover(storageKey: storageKey, keyId: keyId, progress: progress)
        } catch {
            try rethrowAsCancelledIfCancelled(error)
        }
    }

    /// Recover 4S secrets with the account passphrase. See
    /// `recover(withRecoveryKey:)`; prefer a detached task.
    public func recover(
        withPassphrase passphrase: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws(MatrixError) -> RecoveryOutcome {
        do {
            await progress?(.init(phase: .unlocking))
            let (storageKey, keyId) = try await secretStorage.unlock(passphrase: passphrase)
            return try await recover(storageKey: storageKey, keyId: keyId, progress: progress)
        } catch {
            try rethrowAsCancelledIfCancelled(error)
        }
    }

    /// Report task cancellation as `.cancelled` instead of the raw
    /// failure: the transport wraps `CancellationError` in
    /// `.networkError`, and callers cancelling `restoreKeyBackup` or
    /// `recover` branch on the stable case, not message sniffing.
    /// `Never` return keeps `catch` sites to one line; a non-cancelled
    /// error is rethrown unchanged.
    private func rethrowAsCancelledIfCancelled(_ error: any Error) throws(MatrixError) -> Never {
        if Task.isCancelled || error is CancellationError {
            throw MatrixError.cancelled
        }
        if let matrixError = error as? MatrixError {
            if matrixError.isCancellation {
                throw MatrixError.cancelled
            }
            throw matrixError
        }
        // Unreachable: every throwing call above is typed
        // `throws(MatrixError)`. Wrap rather than drop, so a future
        // untyped throw still surfaces with its message.
        throw MatrixError.networkError(String(describing: error))
    }

    /// Download and import every backed-up megolm session. Separate
    /// from `recover` — restores are large and belong behind their own
    /// progress UI. Returns the number of sessions imported.
    /// Cooperative cancellation: `Task.cancel()` stops the import loop
    /// (already-imported sessions are kept) and surfaces as
    /// `MatrixError.cancelled`. An in-flight download aborts with the
    /// task when the transport honors cancellation, otherwise it
    /// reports `.cancelled` as soon as the download returns.
    @discardableResult
    public func restoreKeyBackup(
        privateKey: Data,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws(MatrixError) -> Int {
        do {
            guard let info = try await backup.backupInfo(), let version = info.version else {
                throw MatrixError.recoveryFailed("No key backup on this account")
            }
            guard info.accepts(privateKey: privateKey) else {
                throw MatrixError.recoveryFailed(
                    "The recovery key does not match this account's key backup")
            }
            await progress?(.init(phase: .fetching))
            let sessions = try await backup.downloadSessions(
                version: version, privateKey: privateKey)
            if Task.isCancelled { throw MatrixError.cancelled }
            for (index, session) in sessions.enumerated() {
                if Task.isCancelled { throw MatrixError.cancelled }
                try await roomCrypto.importSession(
                    roomId: session.roomId, sessionId: session.sessionId,
                    export: session.export, origin: session.origin,
                    backedUpVersion: version)
                await progress?(
                    .init(phase: .importing, completed: index + 1, total: sessions.count))
            }
            if Task.isCancelled { throw MatrixError.cancelled }
            await progress?(
                .init(phase: .finishing, completed: sessions.count, total: sessions.count))
            // Imported keys alone change nothing on screen: stored
            // ciphertext must be re-run through the decryptor so the
            // timeline rebuilds with the new sessions.
            _ = await retryTimelineDecryption()
            return sessions.count
        } catch {
            try rethrowAsCancelledIfCancelled(error)
        }
    }

    /// Create a key backup version for `privateKey`, signing `auth_data`
    /// with this device's key and, when held, the master cross-signing
    /// key so other devices can trust the backup. Returns the version.
    /// Storing the private key in secret storage is the caller's step.
    public func createKeyBackup(
        privateKey: Data
    ) async throws(MatrixError) -> String {
        guard let userId, let deviceId else { throw MatrixError.notAuthenticated }
        let publicKey: Data
        do {
            publicKey = try BackupCrypto.publicKey(privateKey: privateKey)
        } catch {
            throw MatrixError.encodingError("Invalid backup key: \(error)")
        }
        guard let message = KeyBackup.signedAuthData(KeyBackup.authData(publicKey: publicKey))
        else { throw MatrixError.encodingError("Cannot encode backup auth_data") }
        var signatures = [
            "ed25519:\(deviceId.value)": try await olm.sign(message)
        ]
        if let master = try await crossSigning.signWithMasterKey(message) {
            signatures[master.keyId] = master.signature
        }
        return try await backup.createBackup(
            publicKey: publicKey, signatures: [userId.value: signatures])
    }

    /// Upload held sessions to the account's key backup shortly after
    /// they arrive. Coalesces bursts into one pass. No-op without a
    /// trusted backup (see `isBackupTrusted`); sessions stay pending and
    /// go up once one is available.
    func scheduleBackupUpload() {
        guard backupUploadTask == nil else {
            backupUploadRequested = true
            return
        }
        backupUploadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            while let self {
                self.backupUploadRequested = false
                do {
                    try await self.uploadPendingSessions()
                } catch {
                    MatrixKitLog.crypto.debug(
                        "RoomCrypto backup upload skipped error=\(error, privacy: .public)"
                    )
                }
                guard self.backupUploadRequested, !Task.isCancelled else { break }
            }
            self?.backupUploadTask = nil
        }
    }

    /// Upload sessions not yet in the current backup version, in
    /// batches. Backup upload needs only the backup public key from the
    /// server, so no private key is involved. Throws when the account
    /// has no usable, trusted backup or an upload fails; sessions stay
    /// pending.
    func uploadPendingSessions() async throws(MatrixError) {
        guard let info = try await backup.backupInfo(), let version = info.version else {
            throw .recoveryFailed("No key backup on this account")
        }
        guard
            info.algorithm == KeyBackup.algorithm,
            let publicKeyB64 = info.publicKey,
            let publicKey = Primitives.base64UnpaddedDecode(publicKeyB64)
        else {
            throw .recoveryFailed("This key backup uses an unsupported algorithm")
        }
        guard await isBackupTrusted(info) else {
            throw .recoveryFailed("This device does not trust the key backup")
        }
        while !Task.isCancelled {
            let batch = await roomCrypto.sessionsPendingBackup(
                version: version, limit: 200)
            guard !batch.isEmpty else { return }
            try await backup.uploadSessions(
                batch, publicKey: publicKey, version: version)
            await roomCrypto.markBackedUp(batch, version: version)
        }
    }

    /// Create the account's first key backup: a fresh key, a version
    /// signed by this device (and the master key, when held), the key
    /// kept on this device, and an upload of the sessions held. Refuses
    /// when a backup already exists, since a new version would orphan
    /// it.
    ///
    /// When the account has no secret storage, this also creates it and
    /// puts the backup key (and the cross-signing keys, when held) in
    /// it, so the returned recovery key unlocks them in any client. An
    /// account that already has secret storage is left alone, since
    /// writing to it needs its key, and the returned recovery key is the
    /// backup key itself; restoring elsewhere then needs that key or a
    /// verified device that shares it.
    public func setUpKeyBackup() async throws(MatrixError) -> NewKeyBackup {
        guard try await backup.backupInfo() == nil else {
            throw .recoveryFailed("This account already has a key backup")
        }
        let privateKey = BackupCrypto.generatePrivateKey()
        let version = try await createKeyBackup(privateKey: privateKey)
        await secrets.cacheBackupKey(privateKey)
        scheduleBackupUpload()
        if let storageKey = await createSecretStorage(backupKey: privateKey) {
            return NewKeyBackup(
                version: version,
                recoveryKey: BackupCrypto.recoveryKey(privateKey: storageKey),
                storedInSecretStorage: true)
        }
        return NewKeyBackup(
            version: version,
            recoveryKey: BackupCrypto.recoveryKey(privateKey: privateKey))
    }

    /// Create secret storage holding the backup key and any cross-signing
    /// keys, and make it the default only once everything is stored.
    /// Returns the storage key, or nil when the account already has
    /// secret storage or any step fails; the backup itself is unaffected.
    private func createSecretStorage(backupKey: Data) async -> Data? {
        do {
            guard try await secretStorage.defaultKeyId() == nil else { return nil }
            let (storageKey, keyId) = try await secretStorage.createKey()
            try await secretStorage.store(
                Primitives.base64UnpaddedEncode(backupKey), as: SecretName.backup,
                keyId: keyId, storageKey: storageKey)
            if let keys = await crossSigning.exportPrivateKeys() {
                for (name, value) in [
                    (SecretName.master, keys.master),
                    (SecretName.selfSigning, keys.selfSigning),
                    (SecretName.userSigning, keys.userSigning),
                ] {
                    try await secretStorage.store(
                        value, as: name, keyId: keyId, storageKey: storageKey)
                }
            }
            try await secretStorage.makeDefault(keyId: keyId)
            return storageKey
        } catch {
            MatrixKitLog.crypto.warning(
                "Secret storage setup failed error=\(error, privacy: .public)")
            return nil
        }
    }

    /// Where this device stands with the account's key backup. Throws
    /// when the server cannot be reached.
    public func keyBackupStatus() async throws(MatrixError) -> KeyBackupStatus {
        guard let info = try await backup.backupInfo(), let version = info.version else {
            return KeyBackupStatus()
        }
        var hasKey = false
        if let key = await secrets.backupKey() {
            hasKey = info.accepts(privateKey: key)
        }
        let progress = await roomCrypto.backupProgress(version: version)
        return KeyBackupStatus(
            exists: true, isTrusted: await isBackupTrusted(info), hasKey: hasKey,
            backedUpSessions: progress.backedUp, pendingSessions: progress.pending,
            unattributedSessions: progress.unattributed)
    }

    /// Upload every pending session now, instead of waiting for the next
    /// scheduled pass, and report the resulting status. Throws when the
    /// account has no trusted backup or an upload fails.
    @discardableResult
    public func backUpKeysNow() async throws(MatrixError) -> KeyBackupStatus {
        try await uploadPendingSessions()
        return try await keyBackupStatus()
    }

    /// Whether this client should upload room keys to `info`: only
    /// backups its own user's trusted keys vouch for, so a malicious
    /// server cannot substitute a key it controls. Trusted when
    /// `auth_data` carries a valid signature from this device, or — once
    /// this session is cross-signing verified — from the master key or
    /// another of our devices the self-signing key signed.
    func isBackupTrusted(_ info: BackupVersionInfo) async -> Bool {
        guard let userId, let deviceId, let version = info.version else { return false }
        if trustedBackupVersions.contains(version) { return true }
        if let ours = try? await olm.signingKey(),
            let key = Primitives.base64UnpaddedDecode(ours),
            info.isSigned(userId: userId, keyId: "ed25519:\(deviceId.value)", by: key)
        {
            trustedBackupVersions.insert(version)
            return true
        }
        guard
            isSessionVerified,
            let queried = try? await keys.queryKeys(users: [userId])
        else { return false }
        let masterKeys = queried.masterKeys?[userId.value]?.keys ?? [:]
        for (keyId, publicKey) in masterKeys {
            if let key = Primitives.base64UnpaddedDecode(publicKey),
                info.isSigned(userId: userId, keyId: keyId, by: key)
            {
                trustedBackupVersions.insert(version)
                return true
            }
        }
        let selfSigning = queried.selfSigningKeys?[userId.value]?.keys.values.first
        for (otherId, device) in queried.deviceKeys[userId.value] ?? [:] {
            guard
                let selfSigning,
                CrossSigning.deviceSignatureValid(device, selfSigningKey: selfSigning),
                let ed = device.keys["ed25519:\(otherId)"],
                let key = Primitives.base64UnpaddedDecode(ed),
                info.isSigned(userId: userId, keyId: "ed25519:\(otherId)", by: key)
            else { continue }
            trustedBackupVersions.insert(version)
            return true
        }
        return false
    }

    /// Ask a peer device for the `m.megolm_backup.v1` private key
    /// (post-verification restore offer). The answer arrives through
    /// the `secrets` event stream as `SecretShareEvent.backupKeyReceived`.
    /// Only peers holding the key can answer — see
    /// `SecretShare/requestBackupKey`.
    @discardableResult
    public func requestBackupKey(
        from userId: UserId, deviceId: String?
    ) async throws(MatrixError) -> String {
        try await secrets.requestBackupKey(from: userId, deviceId: deviceId)
    }

    /// Recover 4S secrets with an already-unlocked storage key (see
    /// `SecretStorage/unlock(recoveryKey:keyId:)`). Imports the
    /// cross-signing private keys, self-signs this device so the
    /// recovery key verifies the session directly, and returns the
    /// backup private key for the separate `restoreKeyBackup` step.
    /// Cooperative cancellation works between the sequential secret
    /// fetches and surfaces as `MatrixError.cancelled` (see
    /// `restoreKeyBackup`).
    public func recover(
        storageKey: Data, keyId: String,
        progress: (@Sendable (KeyFetchProgress) async -> Void)? = nil
    ) async throws(MatrixError) -> RecoveryOutcome {
        // Sequential: `async let` erases typed throws to `any Error`.
        do {
            if Task.isCancelled { throw MatrixError.cancelled }
            await progress?(.init(phase: .fetching, total: 4))
            let masterKey = try await secretStorage.secret(
                SecretName.master, keyId: keyId, storageKey: storageKey)
            await progress?(.init(phase: .fetching, completed: 1, total: 4))
            if Task.isCancelled { throw MatrixError.cancelled }
            let selfKey = try await secretStorage.secret(
                SecretName.selfSigning, keyId: keyId, storageKey: storageKey)
            await progress?(.init(phase: .fetching, completed: 2, total: 4))
            if Task.isCancelled { throw MatrixError.cancelled }
            let userKey = try await secretStorage.secret(
                SecretName.userSigning, keyId: keyId, storageKey: storageKey)
            await progress?(.init(phase: .fetching, completed: 3, total: 4))
            if Task.isCancelled { throw MatrixError.cancelled }
            let backupKey = try await secretStorage.secret(
                "m.megolm_backup.v1", keyId: keyId, storageKey: storageKey)
            await progress?(.init(phase: .fetching, completed: 4, total: 4))
            if Task.isCancelled { throw MatrixError.cancelled }
            await progress?(.init(phase: .finishing))
            var outcome = RecoveryOutcome(crossSigningImported: false)
            if let masterKey, let selfKey, let userKey {
                try await crossSigning.importPrivateKeys(
                    master: masterKey, selfSigning: selfKey, userSigning: userKey)
                outcome.crossSigningImported = true
                // Persist immediately: without this the keys live only in
                // memory and the session is unverified again after restart
                // (the `m.secret.send` path persists on receipt, but
                // recovery never went through it).
                guard await secrets.persist() else {
                    throw MatrixError.recoveryFailed(
                        "Keys recovered but could not be saved on this device")
                }
            }
            if let backupKey, let privateKey = Primitives.base64UnpaddedDecode(backupKey) {
                outcome.backupPrivateKey = privateKey
                // Hold and persist the key so targeted backup fetches
                // and answers to peers' `m.megolm_backup.v1` share
                // requests work across launches.
                await secrets.cacheBackupKey(privateKey)
            }
            if outcome.crossSigningImported, let userId, let deviceId {
                // Unlike the opportunistic heal in
                // `refreshVerificationState` (which swallows upload
                // failures), this propagates: a failed self-signature
                // surfaces as an error, not a silent "still unverified".
                try await crossSigning.signDevice(
                    userId: userId, deviceId: deviceId)
            }
            await refreshVerificationState()
            return outcome
        } catch {
            try rethrowAsCancelledIfCancelled(error)
        }
    }

    /// Send encrypted content: retire the room's Megolm session when a
    /// member has left or it reached the room's rotation limits, share
    /// the session with joined members who lack it, then send
    /// ciphertext.
    /// Shares include our own other devices (they need the session to
    /// read what we send); only our current device is skipped. Pass the
    /// staged local-echo transaction ID so sync confirms the echo.
    /// `eventType` is the inner event type recipients decrypt: a message
    /// unless the content is another kind of event, such as a poll.
    /// A `stickyDurationMs` makes the event sticky (MSC4354).
    @discardableResult
    public func sendEncryptedContent(
        _ roomId: RoomId, _ content: any Encodable & Sendable,
        eventType: String = EventType.roomMessage.rawValue,
        transactionId: TransactionId = .random(),
        stickyDurationMs: Int? = nil
    ) async throws -> EventId {
        let members = try await rooms.joinedMembers(roomId)
        let ownDevice = deviceId
        try await roomCrypto.ensureShared(
            roomId: roomId, users: Array(members.keys),
            excludingDevice: ownDevice)
        return try await roomCrypto.sendEncryptedContent(
            roomId, content, eventType: eventType, deviceId: ownDevice,
            transactionId: transactionId, stickyDurationMs: stickyDurationMs)
    }

    /// The published device that encrypted a decrypted room event in
    /// `roomId`, with its cross-signing status (MSC4153). Uses the
    /// session's current validated origin, falling back to the event's
    /// `encryptionInfo`. Nil for plaintext events, sessions of unknown
    /// origin, or when the sender publishes no matching self-signed
    /// device; such events are unauthenticated. Queries the sender's keys.
    public func senderDevice(
        of event: MessageEvent, in roomId: RoomId
    ) async throws -> SenderDevice? {
        guard let info = event.encryptionInfo else { return nil }
        return try await senderDevice(
            sender: event.sender, encryptionInfo: info, in: event.roomId ?? roomId)
    }

    /// The published device behind `encryptionInfo` for an event `sender`
    /// sent in `roomId`; see `senderDevice(of:in:)`. For callers that
    /// keep the encryption info rather than the event, such as resolved
    /// MatrixRTC members.
    public func senderDevice(
        sender: UserId, encryptionInfo info: EventEncryptionInfo, in roomId: RoomId
    ) async throws -> SenderDevice? {
        let origin = await roomCrypto.sessionOrigin(roomId: roomId, sessionId: info.sessionId)
        guard let curve25519 = origin?.senderKey ?? info.senderCurve25519 else {
            return nil
        }
        return try await olm.senderDevice(
            of: sender, curve25519: curve25519,
            ed25519: origin?.claimedEd25519 ?? info.senderEd25519)
    }

    /// Schedule encrypted content as a delayed event (MSC4140): share the
    /// room's Megolm session as `sendEncryptedContent` does, encrypt now,
    /// and have the server send the `m.room.encrypted` envelope after
    /// `delayMs`. `eventType` is the inner type recipients decrypt.
    /// Returns the `delay_id`.
    @discardableResult
    public func scheduleEncryptedDelayedEvent(
        _ roomId: RoomId, _ content: any Encodable & Sendable,
        eventType: String, delayMs: Int,
        stickyDurationMs: Int? = nil,
        transactionId: TransactionId = .random()
    ) async throws -> String {
        let members = try await rooms.joinedMembers(roomId)
        let ownDevice = deviceId
        try await roomCrypto.ensureShared(
            roomId: roomId, users: Array(members.keys),
            excludingDevice: ownDevice)
        let envelope = try await roomCrypto.encryptContent(
            roomId, content, eventType: eventType, deviceId: ownDevice)
        return try await delayedEvents.schedule(
            roomId, eventType: RoomCrypto.roomEncryptedType, content: envelope,
            delayMs: delayMs, stickyDurationMs: stickyDurationMs,
            transactionId: transactionId)
    }

    /// Choose which devices receive room keys: when sending, on
    /// `shareRoomKey(_:)`, and when answering key requests.
    public func setRoomKeySharingPolicy(_ policy: RoomKeySharingPolicy) async {
        await olm.setRoomKeySharingPolicy(policy)
    }

    /// Force re-sharing the room's current Megolm session with all
    /// joined members, including our own other devices. Membership
    /// changes and rotation limits are handled on the next send (see
    /// `sendEncryptedContent`).
    public func shareRoomKey(_ roomId: RoomId) async throws {
        let members = try await rooms.joinedMembers(roomId)
        let ownDevice = deviceId
        try await roomCrypto.shareRoomKey(
            roomId: roomId, users: Array(members.keys),
            excludingDevice: ownDevice)
    }

    // MARK: - Rooms

    /// Re-run the decryptor over every room's stored ciphertext.
    /// Late-arriving keys — backup restores, room-key shares, sessions
    /// persisted across relaunch — otherwise never refresh
    /// already-stored failures, leaving "Unable to decrypt" placeholders
    /// stuck even though the keys are in the store. Returns the number
    /// of events decrypted. No-op unless `setCiphertextStore` was called.
    @discardableResult
    public func retryTimelineDecryption() async -> Int {
        guard let ciphertextStore else { return 0 }
        guard let rooms = try? await ciphertextStore.knownRoomIds() else {
            return 0
        }
        var total = 0
        for roomId in rooms {
            total += await refreshRoomDecryption(roomId)
        }
        return total
    }

    /// Diagnostic details for an encrypted event that most recently
    /// failed timeline decryption.
    public func decryptionFailure(
        roomId: RoomId, eventId: EventId
    ) async -> RoomCrypto.DecryptionFailure? {
        await roomCrypto.decryptionFailure(roomId: roomId, eventId: eventId)
    }

    /// Re-run the decryptor over one room's stored ciphertext. Returns
    /// the number of events decrypted.
    @discardableResult
    func refreshRoomDecryption(_ roomId: RoomId) async -> Int {
        guard
            let ciphertextStore,
            let decryptor = timelineDecryptor,
            let events = try? await ciphertextStore.encryptedEvents(
                roomId: roomId)
        else { return 0 }
        var changed = 0
        for event in events {
            guard
                let decrypted = await decryptor(event, roomId),
                decrypted.type != RoomCrypto.roomEncryptedType
            else { continue }
            try? await ciphertextStore.replaceEvent(decrypted, roomId: roomId)
            changed += 1
        }
        return changed
    }

    /// Create a room and return its ID.
    @discardableResult
    public func createRoom(_ request: CreateRoomRequest) async throws -> RoomId {
        try await rooms.create(request)
    }

    /// Join a room by ID and return the server-resolved room ID. The
    /// running sync loop delivers membership and room state separately.
    @discardableResult
    public func joinRoom(_ roomId: RoomId) async throws -> RoomId {
        try await rooms.join(roomId)
    }

    /// Join a room by alias and return its resolved room ID. The running
    /// sync loop delivers membership and room state separately.
    @discardableResult
    public func joinRoom(_ alias: RoomAlias) async throws -> RoomId {
        try await rooms.join(alias)
    }

    /// Knock on a room by ID. Syncs after knocking so the `.knock`
    /// membership lands in attached stores, and returns the knocked
    /// room's ID.
    @discardableResult
    public func knockRoom(_ roomId: RoomId, reason: String? = nil) async throws -> RoomId {
        let resolved = try await rooms.knock(roomId, reason: reason)
        try await syncOnce()
        return resolved
    }

    /// Knock on a room by alias. Syncs after knocking so the `.knock`
    /// membership lands in attached stores, and returns the resolved room ID.
    @discardableResult
    public func knockRoom(_ alias: RoomAlias, reason: String? = nil) async throws -> RoomId {
        let resolved = try await rooms.knock(alias, reason: reason)
        try await syncOnce()
        return resolved
    }

    // MARK: - Profiles & push

    /// Observable profile for a user.
    public func profile(for userId: UserId) -> ObservableUserProfile {
        ObservableUserProfile(
            userId: userId, profiles: profile, media: media, localUser: self.userId)
    }

    /// Observable push-rule management.
    public func pushRules() -> ObservablePushRules {
        ObservablePushRules(push: push)
    }
}
