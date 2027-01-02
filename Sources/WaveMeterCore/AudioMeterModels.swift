import Foundation

/// A single time slice of stereo waveform data (peak min/max envelope + RMS energy).
public struct WaveformColumn: Sendable, Equatable {
    public var minL: Float
    public var maxL: Float
    public var rmsL: Float
    public var minR: Float
    public var maxR: Float
    public var rmsR: Float
    public var clipped: Bool

    public init(
        minL: Float = 0,
        maxL: Float = 0,
        rmsL: Float = 0,
        minR: Float = 0,
        maxR: Float = 0,
        rmsR: Float = 0,
        clipped: Bool = false
    ) {
        self.minL = minL
        self.maxL = maxL
        self.rmsL = rmsL
        self.minR = minR
        self.maxR = maxR
        self.rmsR = rmsR
        self.clipped = clipped
    }

    public static let silence = WaveformColumn()

    /// Combined stereo peak amplitude (0...1+).
    public var peakCombined: Float {
        max(max(abs(minL), abs(maxL)), max(abs(minR), abs(maxR)))
    }

    /// Combined stereo RMS amplitude.
    public var rmsCombined: Float {
        sqrt(0.5 * (rmsL * rmsL + rmsR * rmsR))
    }

    /// Combined minimum sample across L and R.
    public var minCombined: Float {
        min(minL, minR)
    }

    /// Combined maximum sample across L and R.
    public var maxCombined: Float {
        max(maxL, maxR)
    }

    /// Peak level in dBFS for color mapping.
    public var peakDB: Double {
        AudioMeterMath.linearToDB(Double(peakCombined))
    }
}

/// Real-time level state for one audio channel.
public struct ChannelMeterState: Sendable, Equatable {
    public var peakDB: Double
    public var rmsDB: Double
    public var peakHoldDB: Double
    public var clipped: Bool

    public init(
        peakDB: Double = -96.0,
        rmsDB: Double = -96.0,
        peakHoldDB: Double = -96.0,
        clipped: Bool = false
    ) {
        self.peakDB = peakDB
        self.rmsDB = rmsDB
        self.peakHoldDB = peakHoldDB
        self.clipped = clipped
    }

    public static let silence = ChannelMeterState()
}

/// Complete immutable snapshot rendered by the UI at 60 FPS.
public struct AudioMeterSnapshot: Sendable, Equatable {
    public var left: ChannelMeterState
    public var right: ChannelMeterState
    public var stereoPeakDB: Double
    public var stereoRMSDB: Double
    public var stereoPeakHoldDB: Double
    public var crestFactorDB: Double
    public var momentaryLUFS: Double
    public var shortTermLUFS: Double
    public var integratedLUFS: Double
    public var correlation: Double
    public var waveformColumns: [WaveformColumn]
    /// Fractional scroll progress (0.0 ..< 1.0) of the newest bin for smooth rigid scrolling without jitter.
    public var scrollFraction: Double
    public var scopeLeft: [Float]
    public var scopeRight: [Float]
    public var sampleRate: Double
    public var channelCount: Int
    public var isSilent: Bool

    public init(
        left: ChannelMeterState = .silence,
        right: ChannelMeterState = .silence,
        stereoPeakDB: Double = -96.0,
        stereoRMSDB: Double = -96.0,
        stereoPeakHoldDB: Double = -96.0,
        crestFactorDB: Double = 0.0,
        momentaryLUFS: Double = -96.0,
        shortTermLUFS: Double = -96.0,
        integratedLUFS: Double = -96.0,
        correlation: Double = 1.0,
        waveformColumns: [WaveformColumn] = [],
        scrollFraction: Double = 0.0,
        scopeLeft: [Float] = [],
        scopeRight: [Float] = [],
        sampleRate: Double = 48000,
        channelCount: Int = 2,
        isSilent: Bool = true
    ) {
        self.left = left
        self.right = right
        self.stereoPeakDB = stereoPeakDB
        self.stereoRMSDB = stereoRMSDB
        self.stereoPeakHoldDB = stereoPeakHoldDB
        self.crestFactorDB = crestFactorDB
        self.momentaryLUFS = momentaryLUFS
        self.shortTermLUFS = shortTermLUFS
        self.integratedLUFS = integratedLUFS
        self.correlation = correlation
        self.waveformColumns = waveformColumns
        self.scrollFraction = scrollFraction
        self.scopeLeft = scopeLeft
        self.scopeRight = scopeRight
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.isSilent = isSilent
    }

    public static let empty = AudioMeterSnapshot()
}

/// Visual rendering mode for the waveform viewport.
public enum WaveformDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case mirrored = "Waveform"
    case stereoSplit = "Stereo L/R"
    case oscilloscope = "Oscilloscope"

    public var id: String { rawValue }
}

/// Horizontal time span for scrolling waveform history.
public enum WaveformTimeWindow: Double, CaseIterable, Identifiable, Sendable {
    case twoSeconds = 2.0
    case fiveSeconds = 5.0
    case tenSeconds = 10.0
    case thirtySeconds = 30.0

    public var id: Double { rawValue }

    public var label: String {
        "\(Int(rawValue))s"
    }
}

/// Peak hold behavior for level meters.
public enum PeakHoldMode: String, CaseIterable, Identifiable, Sendable {
    case twoSeconds = "2s Hold"
    case infinite = "Infinite"

    public var id: String { rawValue }
}

/// Vertical amplitude scaling for waveform display.
public enum WaveformGainScale: Double, CaseIterable, Identifiable, Sendable {
    case x1 = 1.0
    case x2 = 2.0
    case x4 = 4.0

    public var id: Double { rawValue }

    public var label: String {
        "\(Int(rawValue))x"
    }
}

/// How multi-channel audio streams (e.g., 6-channel Audient iD14) are routed into stereo L/R metering.
public enum StereoChannelRouting: Hashable, Sendable, Identifiable {
    /// Unity-gain (0 dB) sum of all stereo pairs: L = ch0 + ch2 + ..., R = ch1 + ch3 + ...
    case allPairsUnity
    /// Tap a single stereo pair starting at `leftIndex` (0 -> Out 1-2, 2 -> Out 3-4, 4 -> Out 5-6).
    case stereoPair(leftIndex: Int)

    public var id: String {
        switch self {
        case .allPairsUnity: return "all"
        case .stereoPair(let idx): return "pair_\(idx)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .allPairsUnity: return "All"
        case .stereoPair(let idx): return "\(idx + 1)–\(idx + 2)"
        }
    }

    public static func options(forChannelCount count: Int) -> [StereoChannelRouting] {
        guard count > 2 else { return [.allPairsUnity] }
        var opts: [StereoChannelRouting] = [.allPairsUnity]
        var idx = 0
        while idx + 1 < count {
            opts.append(.stereoPair(leftIndex: idx))
            idx += 2
        }
        return opts
    }
}

/// Math & formatting helpers for audio metering.
public enum AudioMeterMath {
    public static let floorDB: Double = -96.0
    public static let meterMinDB: Double = -60.0
    public static let meterMaxDB: Double = 0.0

    @inline(__always)
    public static func linearToDB(_ linear: Double) -> Double {
        let clamped = abs(linear)
        guard clamped > 1e-5 else { return floorDB }
        let db = 20.0 * log10(clamped)
        return max(floorDB, db)
    }

    @inline(__always)
    public static func dbToLinear(_ db: Double) -> Double {
        if db <= floorDB { return 0.0 }
        return pow(10.0, db / 20.0)
    }

    /// Maps dBFS (-60...0) to normalized 0...1 using a studio-friendly piecewise/curved scale
    /// that gives extra resolution near the top (-18 to 0 dBFS).
    @inline(__always)
    public static func dbToMeterPosition(_ db: Double, minDB: Double = meterMinDB, maxDB: Double = meterMaxDB) -> Double {
        guard db.isFinite else { return 0.0 }
        if db <= minDB { return 0.0 }
        if db >= maxDB { return 1.0 }
        let linear = (db - minDB) / (maxDB - minDB)
        // Slight exponential emphasis toward 0 dBFS like broadcast/DAW meters
        return pow(linear, 1.35)
    }

    public static func formatDB(_ db: Double) -> String {
        if !db.isFinite || db <= -90.0 {
            return "-∞"
        }
        if db > -0.05 && db < 0.05 {
            return " 0.0"
        }
        return String(format: "%+.1f", db)
    }

    public static func formatLUFS(_ lufs: Double) -> String {
        if !lufs.isFinite || lufs <= -70.0 {
            return "-∞"
        }
        return String(format: "%+.1f", lufs)
    }
}
