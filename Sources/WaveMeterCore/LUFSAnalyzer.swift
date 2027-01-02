import Foundation

/// ITU-R BS.1770-4 two-stage K-weighting biquad filter (Direct Form II Transposed).
/// Matches ITU-R BS.1770-4 Table 2 / libebur128 / LUFSBar exact passband gain for any sample rate.
public struct KWeightingFilter: Sendable {
    private struct Biquad: Sendable {
        let b0: Double, b1: Double, b2: Double
        let a1: Double, a2: Double
        var z1: Double = 0.0
        var z2: Double = 0.0

        @inline(__always)
        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }

        mutating func reset() {
            z1 = 0.0
            z2 = 0.0
        }
    }

    private var shelf: Biquad
    private var highPass: Biquad

    public init(sampleRate: Double) {
        let fs = max(8000.0, sampleRate)

        // Stage 1: Acoustic head-effect high-shelf pre-filter (+4 dB above ~1.68 kHz)
        let f0Shelf = 1681.974450955533
        let gainDB = 3.999843853973347
        let qShelf = 0.7071752369554196
        let kShelf = tan(.pi * f0Shelf / fs)
        let vh = pow(10.0, gainDB / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0Shelf = 1.0 + kShelf / qShelf + kShelf * kShelf

        self.shelf = Biquad(
            b0: (vh + vb * kShelf / qShelf + kShelf * kShelf) / a0Shelf,
            b1: 2.0 * (kShelf * kShelf - vh) / a0Shelf,
            b2: (vh - vb * kShelf / qShelf + kShelf * kShelf) / a0Shelf,
            a1: 2.0 * (kShelf * kShelf - 1.0) / a0Shelf,
            a2: (1.0 - kShelf / qShelf + kShelf * kShelf) / a0Shelf
        )

        // Stage 2: RLB high-pass weighting filter (~38 Hz)
        // Exact ITU-R BS.1770-4 Table 2 / libebur128 numerator [1.0, -2.0, 1.0] (not divided by a0HP)
        let f0HP = 38.13547087602444
        let qHP = 0.5003270373238773
        let kHP = tan(.pi * f0HP / fs)
        let a0HP = 1.0 + kHP / qHP + kHP * kHP

        self.highPass = Biquad(
            b0: 1.0,
            b1: -2.0,
            b2: 1.0,
            a1: 2.0 * (kHP * kHP - 1.0) / a0HP,
            a2: (1.0 - kHP / qHP + kHP * kHP) / a0HP
        )
    }

    @inline(__always)
    public mutating func process(_ x: Double) -> Double {
        highPass.process(shelf.process(x))
    }

    public mutating func reset() {
        shelf.reset()
        highPass.reset()
    }
}

/// Realtime-safe, zero-allocation ITU-R BS.1770-4 / EBU R128 stereo loudness analyzer.
/// Matches LUFSBar's exact 0.05 LU histogram gating and 100 ms hop sub-block integration.
public final class LUFSAnalyzer {
    public static let floorLUFS: Double = -96.0
    private static let absoluteGateLUFS: Double = -70.0
    private static let histogramMinLUFS: Double = -70.0
    private static let histogramMaxLUFS: Double = 12.0
    private static let histogramResolution: Double = 0.05 // 0.05 LU per bin -> 1641 bins (matches LUFSBar)
    private static let histogramSize: Int = Int(((12.0 - (-70.0)) / 0.05).rounded()) + 1

    private var filterL: KWeightingFilter
    private var filterR: KWeightingFilter

    private var samplesPer100ms: Int
    private var currentSampleCount: Int = 0
    private var currentSumSqL: Double = 0.0
    private var currentSumSqR: Double = 0.0

    // 30 x 100ms = 3.0s ring buffer of stereo K-weighted mean-square power (z_L + z_R)
    private var blockRing = [Double](repeating: 0.0, count: 30)
    private var blockWriteIndex: Int = 0
    private var blocksFilled: Int = 0

    // Fixed-memory 0.05 LU histogram for zero-allocation ITU-R BS.1770-4 two-stage gated Integrated LUFS
    private var histCounts = [UInt64](repeating: 0, count: histogramSize)
    private var histPowerSums = [Double](repeating: 0.0, count: histogramSize)
    private var totalGatedCandidates: UInt64 = 0
    private var totalGatedPowerSum: Double = 0.0

    public init(sampleRate: Double = 48000.0) {
        let fs = max(8000.0, sampleRate)
        self.filterL = KWeightingFilter(sampleRate: fs)
        self.filterR = KWeightingFilter(sampleRate: fs)
        self.samplesPer100ms = max(1, Int((fs * 0.100).rounded()))
    }

    public func reconfigure(sampleRate: Double) {
        let fs = max(8000.0, sampleRate)
        filterL = KWeightingFilter(sampleRate: fs)
        filterR = KWeightingFilter(sampleRate: fs)
        samplesPer100ms = max(1, Int((fs * 0.100).rounded()))
        resetAll()
    }

    public func resetAll() {
        filterL.reset()
        filterR.reset()
        currentSampleCount = 0
        currentSumSqL = 0
        currentSumSqR = 0
        for i in 0..<blockRing.count {
            blockRing[i] = 0.0
        }
        blockWriteIndex = 0
        blocksFilled = 0
        resetIntegrated()
    }

    public func resetIntegrated() {
        for i in 0..<Self.histogramSize {
            histCounts[i] = 0
            histPowerSums[i] = 0.0
        }
        totalGatedCandidates = 0
        totalGatedPowerSum = 0.0
    }

    /// Ingest a single stereo sample pair (zero heap allocations).
    @inline(__always)
    public func ingestSample(left: Double, right: Double) {
        let wl = filterL.process(left)
        let wr = filterR.process(right)
        currentSumSqL += wl * wl
        currentSumSqR += wr * wr
        currentSampleCount += 1

        if currentSampleCount >= samplesPer100ms {
            commit100msBlock()
        }
    }

    private func commit100msBlock() {
        let invN = 1.0 / Double(max(1, currentSampleCount))
        // Stereo BS.1770-4 channel weights: G_L = 1.0, G_R = 1.0
        let blockPower = (currentSumSqL + currentSumSqR) * invN
        currentSampleCount = 0
        currentSumSqL = 0
        currentSumSqR = 0

        blockRing[blockWriteIndex] = blockPower
        blockWriteIndex = (blockWriteIndex + 1) % 30
        if blocksFilled < 30 {
            blocksFilled += 1
        }

        // Feed 400ms (4-block) gating window into Integrated histogram once 400ms is available
        if blocksFilled >= 4 {
            let power400ms = averageRecentBlocks(4)
            let lufs400ms = Self.powerToLUFS(power400ms)
            if lufs400ms > Self.absoluteGateLUFS && power400ms > 0 && power400ms.isFinite {
                let bin = Self.binIndex(for: lufs400ms)
                histCounts[bin] &+= 1
                histPowerSums[bin] += power400ms
                totalGatedCandidates &+= 1
                totalGatedPowerSum += power400ms
            }
        }
    }

    public func readMetrics() -> (momentary: Double, shortTerm: Double, integrated: Double) {
        let momentary: Double
        if blocksFilled >= 4 {
            momentary = Self.powerToLUFS(averageRecentBlocks(4))
        } else if blocksFilled > 0 {
            momentary = Self.powerToLUFS(averageRecentBlocks(blocksFilled))
        } else {
            momentary = Self.floorLUFS
        }

        // Matches LUFSBar: starts showing Short-Term from the first 100ms block and grows up to 3.0s (30 blocks)
        let shortTerm: Double
        if blocksFilled > 0 {
            shortTerm = Self.powerToLUFS(averageRecentBlocks(min(30, blocksFilled)))
        } else {
            shortTerm = Self.floorLUFS
        }

        let integrated = computeIntegratedLUFS()
        return (momentary, shortTerm, integrated)
    }

    private func averageRecentBlocks(_ count: Int) -> Double {
        guard count > 0 else { return 0.0 }
        var sum = 0.0
        for i in 1...count {
            let idx = (blockWriteIndex - i + 30) % 30
            sum += blockRing[idx]
        }
        return sum / Double(count)
    }

    private func computeIntegratedLUFS() -> Double {
        guard totalGatedCandidates > 0, totalGatedPowerSum > 0 else {
            return Self.floorLUFS
        }

        // Stage 1: ungated average above -70 LUFS -> relative gate threshold (-10 LU)
        let ungatedAvg = totalGatedPowerSum / Double(totalGatedCandidates)
        let relativeThreshold = Self.powerToLUFS(ungatedAvg) - 10.0

        // Stage 2: average all blocks whose bin center exceeds relativeThreshold (matches LUFSBar)
        let startBin = Self.binIndex(for: relativeThreshold)
        var gatedCount: UInt64 = 0
        var gatedSum = 0.0
        for b in startBin..<Self.histogramSize {
            let c = histCounts[b]
            if c == 0 { continue }
            if Self.lufsForBin(b) > relativeThreshold {
                gatedCount &+= c
                gatedSum += histPowerSums[b]
            }
        }

        guard gatedCount > 0, gatedSum > 0 else {
            return Self.floorLUFS
        }
        return Self.powerToLUFS(gatedSum / Double(gatedCount))
    }

    @inline(__always)
    private static func binIndex(for lufs: Double) -> Int {
        let clamped = min(histogramMaxLUFS, max(histogramMinLUFS, lufs))
        let idx = Int(((clamped - histogramMinLUFS) / histogramResolution).rounded(.down))
        return min(histogramSize - 1, max(0, idx))
    }

    @inline(__always)
    private static func lufsForBin(_ index: Int) -> Double {
        histogramMinLUFS + (Double(index) + 0.5) * histogramResolution
    }

    @inline(__always)
    private static func powerToLUFS(_ power: Double) -> Double {
        guard power > 1e-12 else { return floorLUFS }
        return max(floorLUFS, -0.691 + 10.0 * log10(power))
    }
}
