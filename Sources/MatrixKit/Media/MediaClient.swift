import Foundation
import MatrixKitCrypto

/// Media upload/download/thumbnail. Downloads prefer the authenticated
/// media API (`/_matrix/client/v1/media/...`), falling back to the legacy
/// unauthenticated endpoints (`/_matrix/media/v3/...`).
public actor MediaClient {
    private let transport: MatrixTransport
    private let session: Session

    public init(transport: MatrixTransport, session: Session) {
        self.transport = transport
        self.session = session
    }

    private func token() async throws(MatrixError) -> String {
        let token = await session.accessToken
        guard !token.isEmpty else { throw .notAuthenticated }
        return token
    }

    // MARK: - Upload

    /// Upload bytes (`POST /upload?filename=`). Returns the `mxc://` URI.
    ///
    /// When `onProgress` is set, the body streams in chunks and the
    /// callback receives the upload fraction (`sent / total`, ending
    /// at 1) as the channel drains.
    public func upload(
        _ data: Data, mimeType: String, filename: String? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws(MatrixError) -> MXCURI {
        var query: [String: String]? = nil
        if let filename { query = ["filename": filename] }
        let (status, body) = try await transport.sendBytes(
            .post, path: "/_matrix/media/v3/upload",
            query: query, bytes: data, contentType: mimeType,
            accessToken: try await token(), onProgress: onProgress,
            lane: .background
        )
        guard (200..<300).contains(status) else {
            throw await transport.failure(
                status: status, data: body, path: "/_matrix/media/v3/upload")
        }
        let response: UploadResponse
        do {
            response = try JSONDecoder().decode(UploadResponse.self, from: body)
        } catch {
            throw .decodingError("upload: \(error.localizedDescription)")
        }
        return try MXCURI(response.contentUri)
    }

    // MARK: - Config

    /// Fetch the media repository's limits, preferring the authenticated
    /// endpoint (`GET /_matrix/client/v1/media/config`) and falling back to
    /// the legacy one on 404 (older homeservers).
    public func config() async throws(MatrixError) -> MediaConfig {
        let accessToken = try await token()
        let (status, data) = try await transport.sendBytes(
            .get, path: "/_matrix/client/v1/media/config",
            bytes: Data(), contentType: "application/json",
            accessToken: accessToken, lane: .background
        )
        var (finalStatus, finalData, path) = (status, data, "/_matrix/client/v1/media/config")
        if status == 404 {
            path = "/_matrix/media/v3/config"
            (finalStatus, finalData) = try await transport.sendBytes(
                .get, path: path, bytes: Data(), contentType: "application/json",
                accessToken: accessToken, lane: .background
            )
        }
        guard (200..<300).contains(finalStatus) else {
            throw await transport.failure(status: finalStatus, data: finalData, path: path)
        }
        do {
            return try JSONDecoder().decode(MediaConfig.self, from: finalData)
        } catch {
            throw .decodingError("media config: \(error.localizedDescription)")
        }
    }

    // MARK: - Download

    /// Download media bytes, preferring the authenticated media API
    /// (`GET /_matrix/client/v1/media/download/...`) and falling back to
    /// the legacy endpoint on 404 (older homeservers).
    public func download(_ uri: MXCURI, timeoutSeconds: Int = 60) async throws(MatrixError) -> Data {
        guard let (server, mediaId) = uri.components else {
            throw .invalidIdentifier("Malformed MXC URI: \(uri)")
        }
        let encoded = "\(server.pathSegmentEncoded)/\(mediaId.pathSegmentEncoded)"
        let accessToken = try await token()
        var (status, data) = try await transport.sendBytes(
            .get,
            path: "/_matrix/client/v1/media/download/\(encoded)",
            bytes: Data(), contentType: "application/octet-stream",
            accessToken: accessToken,
            timeoutSeconds: timeoutSeconds, lane: .background
        )
        if status == 404 {
            (status, data) = try await transport.sendBytes(
                .get,
                path: "/_matrix/media/v3/download/\(encoded)",
                bytes: Data(), contentType: "application/octet-stream",
                accessToken: accessToken,
                timeoutSeconds: timeoutSeconds, lane: .background
            )
        }
        guard (200..<300).contains(status) else {
            throw MatrixError.unexpectedStatus(status, body: nil)
        }
        return data
    }

    /// Fetch a thumbnail, preferring the authenticated media API
    /// (`GET /_matrix/client/v1/media/thumbnail/...`) and falling back to
    /// the legacy endpoint on 404 (older homeservers).
    public func thumbnail(
        _ uri: MXCURI, width: Int, height: Int, method: ThumbnailMethod = .scale
    ) async throws(MatrixError) -> Data {
        guard let (server, mediaId) = uri.components else {
            throw .invalidIdentifier("Malformed MXC URI: \(uri)")
        }
        let encoded = "\(server.pathSegmentEncoded)/\(mediaId.pathSegmentEncoded)"
        let query = [
            "width": "\(width)",
            "height": "\(height)",
            "method": method.rawValue,
        ]
        let accessToken = try await token()
        var (status, data) = try await transport.sendBytes(
            .get,
            path: "/_matrix/client/v1/media/thumbnail/\(encoded)",
            query: query,
            bytes: Data(), contentType: "application/octet-stream",
            accessToken: accessToken, lane: .background
        )
        if status == 404 {
            (status, data) = try await transport.sendBytes(
                .get,
                path: "/_matrix/media/v3/thumbnail/\(encoded)",
                query: query,
                bytes: Data(), contentType: "application/octet-stream",
                accessToken: accessToken, lane: .background
            )
        }
        guard (200..<300).contains(status) else {
            throw MatrixError.unexpectedStatus(status, body: nil)
        }
        return data
    }

    /// Resolve an `mxc://` URI to an authenticated HTTP download URL.
    /// (Useful for `AsyncImage` and friends; caller attaches the token.)
    public func httpURL(for uri: MXCURI) async -> URL? {
        guard let (server, mediaId) = uri.components else { return nil }
        let homeserver = session.homeserver
        // String concatenation (not `appendingPathComponent`, which would
        // re-encode the pre-encoded segments — see `pathSegmentEncoded`).
        var root = homeserver.absoluteString
        if root.hasSuffix("/") { root.removeLast() }
        return URL(
            string:
                root + "/_matrix/media/v3/download/\(server.pathSegmentEncoded)/\(mediaId.pathSegmentEncoded)"
        )
    }

    // MARK: - Encrypted files

    /// Download an encrypted file and decrypt it: verifies the SHA-256
    /// hash, then AES-CTR-decrypts with the file key.
    public func downloadDecrypted(
        _ file: EncryptedFile, timeoutSeconds: Int = 60
    ) async throws(MatrixError) -> Data {
        guard let uri = try? MXCURI(file.url) else {
            throw .invalidIdentifier("Malformed encrypted file URL: \(file.url)")
        }
        return try Self.decryptFile(
            try await download(uri, timeoutSeconds: timeoutSeconds), file: file)
    }

    /// Verify the hash and decrypt file bytes (pure).
    ///
    /// Counter width follows the file dict's `v` label (64-bit for v1/v2,
    /// full-block for v0), matching `matrix-encrypt-attachment`.
    public static func decryptFile(
        _ data: Data, file: EncryptedFile
    ) throws(MatrixError) -> Data {
        guard
            let key = Primitives.base64URLDecode(file.key.key), key.count == 32,
            let iv = Primitives.base64UnpaddedDecode(file.iv), iv.count == 16
        else {
            throw .encodingError("Encrypted file has a malformed key or IV")
        }
        if let expectedHash = file.hashes["sha256"],
            let expected = Primitives.base64UnpaddedDecode(expectedHash),
            !Primitives.constantTimeEqual(Primitives.sha256(data), expected)
        {
            throw .encodingError("Encrypted file hash mismatch")
        }
        let counterBits = (file.version == "v1" || file.version == "v2") ? 64 : 128
        do {
            return try AESCTR.decrypt(
                key: key, iv: iv, ciphertext: data, counterBits: counterBits)
        } catch {
            throw .encodingError("Cannot decrypt file: \(error)")
        }
    }

    /// Encrypt bytes for upload (attachment protocol v2): a random
    /// 256-bit key plus a 16-byte counter block whose first 8 bytes are
    /// random and whose low 8 bytes are zero. The iv/hash fields use
    /// standard unpadded base64 like the reference
    /// `matrix-encrypt-attachment`; only the JWK `k` is base64url.
    /// Returns the ciphertext plus a file dict without URL (the caller
    /// uploads the ciphertext, then sets `url`).
    public static func encryptFile(_ data: Data) throws(MatrixError) -> (
        ciphertext: Data, key: AttachmentKey, iv: String, hash: String
    ) {
        var keyBytes = [UInt8](repeating: 0, count: 32)
        var nonceBytes = [UInt8](repeating: 0, count: 8)
        for index in keyBytes.indices { keyBytes[index] = UInt8.random(in: 0...255) }
        for index in nonceBytes.indices { nonceBytes[index] = UInt8.random(in: 0...255) }
        let key = Data(keyBytes)
        let counter = Data(nonceBytes) + Data(repeating: 0, count: 8)
        let ciphertext: Data
        do {
            ciphertext = try AESCTR.encrypt(
                key: key, iv: counter, plaintext: data, counterBits: 64)
        } catch {
            throw .encodingError("Cannot encrypt file: \(error)")
        }
        return (
            ciphertext,
            AttachmentKey(key: Primitives.base64URLEncode(key)),
            Primitives.base64UnpaddedEncode(counter),
            Primitives.base64UnpaddedEncode(Primitives.sha256(ciphertext)))
    }

    /// Encrypt and upload bytes, returning the completed file dict.
    ///
    /// `onProgress` covers the single ciphertext upload (0 to 1); callers
    /// with additional uploads (e.g. thumbnails) weight the phases.
    public func uploadEncrypted(
        _ data: Data, mimeType: String, filename: String? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws(MatrixError) -> EncryptedFile {
        let encrypted = try Self.encryptFile(data)
        let mxc = try await upload(
            encrypted.ciphertext, mimeType: "application/octet-stream",
            filename: filename, onProgress: onProgress)
        return EncryptedFile(
            url: mxc.value,
            key: encrypted.key,
            iv: encrypted.iv,
            hashes: ["sha256": encrypted.hash])
    }
}

/// Thumbnail scaling method.
public enum ThumbnailMethod: String, Hashable, Sendable {
    case crop
    case scale
}

/// `GET /media/config` response body.
public struct MediaConfig: Hashable, Sendable, Codable {
    /// Maximum upload size in bytes; nil when the server doesn't advertise one.
    public var uploadSize: Int?

    public init(uploadSize: Int? = nil) {
        self.uploadSize = uploadSize
    }

    private enum CodingKeys: String, CodingKey {
        case uploadSize = "m.upload.size"
    }
}

/// `POST /upload` response body.
public struct UploadResponse: Hashable, Sendable, Codable {
    /// The uploaded content's `mxc://` URI.
    public var contentUri: String

    public init(contentUri: String) {
        self.contentUri = contentUri
    }

    private enum CodingKeys: String, CodingKey {
        case contentUri = "content_uri"
    }
}
