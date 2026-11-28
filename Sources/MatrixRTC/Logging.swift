import os

/// Unified-logging loggers for MatrixRTC, under MatrixKit's subsystem so
/// one predicate (`subsystem == "app.subpop.MatrixKit"`) still captures
/// every SDK line. Follows MatrixKit's convention: identifiers log
/// `.private(mask: .hash)`; reasons, counts, and indices log `.public`.
enum MatrixRTCLog {
    /// `m.per_member` media key distribution (`RTCEncryption`).
    static let encryption = Logger(subsystem: "app.subpop.MatrixKit", category: "RTCEncryption")
}
