import Foundation

/// Realtime-safe, zero-allocation adaptive jitter buffer estimator.
/// Measures actual CoreAudio callback inter-arrival intervals and computes the tightest
/// safe waveform scroll cushion (e.g. ~22–30 ms on wired/internal audio, up to 120 ms on bursty Bluetooth).
public struct AdaptiveJitterEstimator: Sendable {
    public static let minCushionSeconds: Double = 0.022
    public static let maxCushionSeconds: Double = 0.120
    public static let defaultCushionSeconds: Double = 0.032

    private var lastArrivalTime: Double = 0.0
    private var burstEnvelopeSeconds: Double = 0.014
    private var hasMeasurement: Bool = false

    /// Slow release time constant (~8 seconds) so the cushion shrinks smoothly without oscillating.
    private let releaseTauSeconds: Double = 8.0
    /// Margin factor above observed max burst + one display-frame safety margin (12 ms).
    private let burstMultiplier: Double = 1.5
    private let displayMarginSeconds: Double = 0.012

    public init() {}

    public mutating func reset() {
        lastArrivalTime = 0.0
        burstEnvelopeSeconds = 0.014
        hasMeasurement = false
    }

    /// Call once per audio callback with a monotonic timestamp in seconds (e.g. CACurrentMediaTime()).
    @inline(__always)
    public mutating func recordArrival(at timestampSeconds: Double) {
        guard timestampSeconds > 0 else { return }
        if lastArrivalTime > 0 {
            let delta = timestampSeconds - lastArrivalTime
            // Ignore pathological gaps (e.g. sleep/wake or source switch > 250ms) and sub-millisecond duplicates
            if delta >= 0.002 && delta <= 0.250 {
                let clampedDelta = min(0.100, delta)
                if !hasMeasurement {
                    burstEnvelopeSeconds = clampedDelta
                    hasMeasurement = true
                } else if clampedDelta >= burstEnvelopeSeconds {
                    // Fast attack: immediately expand envelope to cover larger hardware bursts
                    burstEnvelopeSeconds = burstEnvelopeSeconds + (clampedDelta - burstEnvelopeSeconds) * 0.65
                } else {
                    // Slow decay: gradually tighten latency when stream is consistently steady
                    let alpha = 1.0 - exp(-delta / releaseTauSeconds)
                    burstEnvelopeSeconds += alpha * (clampedDelta - burstEnvelopeSeconds)
                }
            }
        }
        lastArrivalTime = timestampSeconds
    }

    /// Current recommended waveform scroll cushion in seconds.
    public var recommendedCushionSeconds: Double {
        guard hasMeasurement else { return Self.defaultCushionSeconds }
        let raw = burstEnvelopeSeconds * burstMultiplier + displayMarginSeconds
        return max(Self.minCushionSeconds, min(Self.maxCushionSeconds, raw))
    }
}
