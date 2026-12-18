import Foundation
import Testing

@testable import MatrixKit

/// RFC 6298 round-trip estimation for latency-scaled deadlines.
@Suite("LatencyEstimator")
struct LatencyEstimatorTests {
    @Test("Before any sample the timeout is the initial one")
    func initial() {
        #expect(LatencyEstimator().timeout == LatencyEstimator.initialTimeout)
        #expect(LatencyEstimator().smoothed == nil)
    }

    @Test("The first sample seeds the average and half its value as deviation")
    func firstSample() {
        var estimator = LatencyEstimator()
        estimator.record(.seconds(2))
        #expect(estimator.smoothed == .seconds(2))
        #expect(estimator.variation == .seconds(1))
        // 2 s + 4 × 1 s.
        #expect(estimator.timeout == .seconds(6))
    }

    @Test("Steady samples converge and shrink the deviation")
    func converges() {
        var estimator = LatencyEstimator()
        for _ in 0..<60 { estimator.record(.milliseconds(400)) }
        let smoothed = estimator.smoothed ?? .zero
        #expect(abs((smoothed - .milliseconds(400)) / .milliseconds(1)) < 1)
        #expect(estimator.variation < .milliseconds(5))
    }

    @Test("A fast network still waits at least the minimum timeout")
    func floor() {
        var estimator = LatencyEstimator()
        for _ in 0..<60 { estimator.record(.milliseconds(20)) }
        #expect(estimator.timeout == LatencyEstimator.minimumTimeout)
    }

    @Test("A slow, jittery network stretches the timeout")
    func stretches() {
        var estimator = LatencyEstimator()
        for index in 0..<40 {
            estimator.record(index.isMultiple(of: 2) ? .milliseconds(600) : .seconds(3))
        }
        #expect(estimator.timeout > .seconds(4))
    }
}
