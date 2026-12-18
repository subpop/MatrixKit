import Foundation

/// Homeserver round-trip estimate, kept the way TCP keeps its
/// retransmission timer (RFC 6298): a smoothed round-trip time, its mean
/// deviation, and a timeout derived from both. Callers use the timeout to
/// scale their own deadlines to the current network rather than to a
/// fixed number of seconds.
public struct LatencyEstimator: Hashable, Sendable {
    /// Smoothed round-trip time; nil before the first sample.
    public private(set) var smoothed: Duration?
    /// Mean deviation of round-trip times.
    public private(set) var variation: Duration = .zero

    /// RFC 6298 gains: 1/8 for the average, 1/4 for the deviation.
    private static let alpha = 0.125
    private static let beta = 0.25
    /// RFC 6298 suggests a 1 s floor; requests here carry server work, so
    /// a sub-second timeout would only cause spurious give-ups.
    public static let minimumTimeout: Duration = .seconds(1)
    /// The timeout before any sample: RFC 6298's initial value.
    public static let initialTimeout: Duration = .seconds(1)

    public init() {}

    /// Fold in one successful request's duration.
    public mutating func record(_ sample: Duration) {
        guard let smoothed else {
            self.smoothed = sample
            variation = sample / 2
            return
        }
        let deviation = abs(Self.seconds(smoothed) - Self.seconds(sample))
        variation = .seconds(
            (1 - Self.beta) * Self.seconds(variation) + Self.beta * deviation)
        self.smoothed = .seconds(
            (1 - Self.alpha) * Self.seconds(smoothed) + Self.alpha * Self.seconds(sample))
    }

    /// How long a request may take before it is likely lost or stalled:
    /// smoothed + 4 × variation, at least `minimumTimeout`.
    public var timeout: Duration {
        guard let smoothed else { return Self.initialTimeout }
        return max(Self.minimumTimeout, smoothed + variation * 4)
    }

    private static func seconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

/// How the homeserver connection is doing, for deadlines that should
/// stretch on a slow network and shrink on a fast one.
public struct NetworkHealth: Hashable, Sendable {
    /// The current request timeout estimate (see `LatencyEstimator`).
    public var requestTimeout: Duration
    /// When the homeserver last answered any request, or nil if never.
    public var lastResponseAt: Date?

    public init(requestTimeout: Duration, lastResponseAt: Date?) {
        self.requestTimeout = requestTimeout
        self.lastResponseAt = lastResponseAt
    }
}
