import Foundation
import CoreGraphics

/// First-order exponential low-pass filter used internally by `OneEuroFilter`.
private struct LowPassFilter: Sendable {
    private var previous: Double = 0
    private var initialized: Bool = false

    mutating func reset() {
        previous = 0
        initialized = false
    }

    mutating func filter(_ value: Double, alpha: Double) -> Double {
        if !initialized {
            initialized = true
            previous = value
            return value
        }
        let clampedAlpha = min(max(alpha, 0.0), 1.0)
        let filtered = clampedAlpha * value + (1.0 - clampedAlpha) * previous
        previous = filtered
        return filtered
    }

    var lastValue: Double { previous }
    var isInitialized: Bool { initialized }
}

/// Speed-adaptive 1-Euro Filter (Casiez, Roussel, Vogel — CHI 2012).
/// Eliminates jitter when still while keeping drag latency low during fast motion.
public struct OneEuroFilter: Sendable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double

    private var valueFilter = LowPassFilter()
    private var derivativeFilter = LowPassFilter()
    private var lastTimestamp: Double?

    public init(minCutoff: Double = 1.2, beta: Double = 0.015, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    public mutating func reset() {
        valueFilter.reset()
        derivativeFilter.reset()
        lastTimestamp = nil
    }

    public mutating func filter(_ value: Double, timestamp: Double) -> Double {
        guard let prevTime = lastTimestamp, valueFilter.isInitialized else {
            lastTimestamp = timestamp
            return valueFilter.filter(value, alpha: 1.0)
        }

        let dt = max(timestamp - prevTime, 1.0 / 240.0)
        lastTimestamp = timestamp

        // If tracking paused for >0.5s, re-seed cleanly to avoid velocity spikes.
        if dt > 0.5 {
            reset()
            lastTimestamp = timestamp
            return valueFilter.filter(value, alpha: 1.0)
        }

        let dValue = (value - valueFilter.lastValue) / dt
        let edValue = derivativeFilter.filter(dValue, alpha: Self.alpha(cutoff: derivativeCutoff, dt: dt))
        let cutoff = minCutoff + beta * abs(edValue)
        return valueFilter.filter(value, alpha: Self.alpha(cutoff: cutoff, dt: dt))
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * .pi * max(cutoff, 1e-4))
        return 1.0 / (1.0 + tau / dt)
    }
}

/// 2D point wrapper around two independent `OneEuroFilter` instances.
public struct OneEuroPointFilter: Sendable {
    private var xFilter: OneEuroFilter
    private var yFilter: OneEuroFilter

    public init(minCutoff: Double = 1.2, beta: Double = 0.018, derivativeCutoff: Double = 1.0) {
        self.xFilter = OneEuroFilter(minCutoff: minCutoff, beta: beta, derivativeCutoff: derivativeCutoff)
        self.yFilter = OneEuroFilter(minCutoff: minCutoff, beta: beta, derivativeCutoff: derivativeCutoff)
    }

    public mutating func reset() {
        xFilter.reset()
        yFilter.reset()
    }

    public mutating func filter(_ point: CGPoint, timestamp: Double) -> CGPoint {
        CGPoint(
            x: xFilter.filter(Double(point.x), timestamp: timestamp),
            y: yFilter.filter(Double(point.y), timestamp: timestamp)
        )
    }
}
