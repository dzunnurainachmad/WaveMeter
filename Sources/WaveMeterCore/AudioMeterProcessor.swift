import Foundation

/// Realtime-safe, low-CPU audio metering & waveform DSP processor.
/// Uses 256-frame sub-block accumulation for auto-vectorized inner loops and zero heap allocations
/// on the audio thread.
public final class AudioMeterProcessor {
    // MARK: - Constants

    /// Internal waveform column storage rate (120 columns/sec -> 2x finer detail in 2s mode).
    public static let columnsPerSecond: Double = 120.0
    /// Maximum stored history in seconds (30s * 120 cols/s = 3600 columns).
    public static let maxHistorySeconds: Double = 30.0
    /// Ring buffer capacity for waveform history.
    public let historyCapacity: Int
    /// Ring buffer capacity for live oscilloscope samples.
    public let scopeCapacity: Int = 2048
    /// Number of samples exported in each oscilloscope snapshot.
    public let scopeWindowSize: Int = 384

    // MARK: - Configuration

    public private(set) var sampleRate: Double
    public private(set) var channelCount: Int
    public var peakHoldMode: PeakHoldMode = .twoSeconds

    // DAW-standard clip detection:
    // - Float overload: |sample| > +0.01 dBFS (1.00115) triggers immediately
    // - Full-scale flat-top: >= 3 consecutive samples at |sample| >= 1.0 (0.0 dBFS) on the same channel
    private let overloadThreshold: Float = 1.00115 // +0.01 dBFS
    private let fullScaleThreshold: Float = 1.0
    private let consecutiveFullScaleForClip: Int = 3
    private var consecutiveFullScaleL: Int = 0
    private var consecutiveFullScaleR: Int = 0

    // MARK: - Meter Ballistics State

    private let rmsTau: Double = 0.300
    private let corrTau: Double = 0.250
    private let peakDecayDBPerSec: Double = 22.0
    private let peakHoldDecayDBPerSec: Double = 18.0
    private var peakHoldDurationSamples: Int = 96000

    private var meanSquareL: Double = 0.0
    private var meanSquareR: Double = 0.0

    private var displayPeakL: Double = 0.0
    private var displayPeakR: Double = 0.0

    private var peakHoldL: Double = 0.0
    private var peakHoldR: Double = 0.0
    private var peakHoldSamplesRemainingL: Int = 0
    private var peakHoldSamplesRemainingR: Int = 0

    private var clippedL: Bool = false
    private var clippedR: Bool = false

    // Stereo phase correlation accumulators
    private var corrNum: Double = 0.0
    private var corrDenL: Double = 0.0
    private var corrDenR: Double = 0.0

    // ITU-R BS.1770-4 Loudness analyzer
    private let lufsAnalyzer: LUFSAnalyzer

    // MARK: - Waveform Column Ring Buffer

    private var columns: [WaveformColumn]
    private var columnWriteIndex: Int = 0
    private var totalColumnsWritten: UInt64 = 0
    private var samplesPerColumn: Int = 400
    private var bucketSampleCount: Int = 0

    private var curMinL: Float = 0
    private var curMaxL: Float = 0
    private var curSumSqL: Double = 0
    private var curMinR: Float = 0
    private var curMaxR: Float = 0
    private var curSumSqR: Double = 0
    private var curClipped: Bool = false

    /// Tracks consecutive silent waveform columns so the UI can enter ultra-low-CPU idle mode.
    private var consecutiveSilentColumns: Int = 0

    // MARK: - Oscilloscope Ring Buffer

    private var scopeBufL: [Float]
    private var scopeBufR: [Float]
    private var scopeWriteIndex: Int = 0

    // MARK: - Init & Configuration

    public init(sampleRate: Double = 48000, channelCount: Int = 2) {
        self.sampleRate = max(8000, sampleRate)
        self.channelCount = max(1, channelCount)
        // Extra 3 seconds (360 cols) headroom beyond maxHistorySeconds so 30s mode never wraps on visible edge
        self.historyCapacity = Int(Self.columnsPerSecond * Self.maxHistorySeconds) + 360
        self.columns = [WaveformColumn](repeating: .silence, count: self.historyCapacity)
        self.scopeBufL = [Float](repeating: 0, count: scopeCapacity)
        self.scopeBufR = [Float](repeating: 0, count: scopeCapacity)
        self.consecutiveSilentColumns = self.historyCapacity
        self.lufsAnalyzer = LUFSAnalyzer(sampleRate: self.sampleRate)
        recomputeConstants()
    }

    public func reconfigure(sampleRate: Double, channelCount: Int) {
        self.sampleRate = max(8000, sampleRate)
        self.channelCount = max(1, channelCount)
        lufsAnalyzer.reconfigure(sampleRate: self.sampleRate)
        recomputeConstants()
        reset()
    }

    private func recomputeConstants() {
        peakHoldDurationSamples = Int(2.0 * sampleRate)
        samplesPerColumn = max(1, Int((sampleRate / Self.columnsPerSecond).rounded()))
    }

    /// Exact hardware column production rate (accounts for integer rounding at 44.1 kHz etc.).
    public var actualColumnsPerSecond: Double {
        sampleRate / Double(max(1, samplesPerColumn))
    }

    /// Exact continuous write head position in raw columns.
    public var exactAudioColumnHead: Double {
        Double(totalColumnsWritten) + Double(bucketSampleCount) / Double(max(1, samplesPerColumn))
    }

    /// True when both live meters (below -62 dBFS) AND the entire visible waveform window are silent.
    public func isWindowFullySilent(windowSeconds: Double) -> Bool {
        let neededCols = Int((max(0.5, min(Self.maxHistorySeconds, windowSeconds)) * actualColumnsPerSecond).rounded())
        return consecutiveSilentColumns >= neededCols && displayPeakL < 0.0008 && displayPeakR < 0.0008
    }

    /// Resets peaks, clips, waveform history, and oscilloscope buffer.
    public func reset() {
        meanSquareL = 0
        meanSquareR = 0
        displayPeakL = 0
        displayPeakR = 0
        peakHoldL = 0
        peakHoldR = 0
        peakHoldSamplesRemainingL = 0
        peakHoldSamplesRemainingR = 0
        clippedL = false
        clippedR = false
        consecutiveFullScaleL = 0
        consecutiveFullScaleR = 0
        corrNum = 0
        corrDenL = 0
        corrDenR = 0

        for i in 0..<historyCapacity {
            columns[i] = .silence
        }
        columnWriteIndex = 0
        totalColumnsWritten = 0
        consecutiveSilentColumns = historyCapacity
        resetCurrentBucket()

        for i in 0..<scopeCapacity {
            scopeBufL[i] = 0
            scopeBufR[i] = 0
        }
        scopeWriteIndex = 0
        lufsAnalyzer.resetAll()
    }

    /// Resets peak holds, clip indicators, and Integrated LUFS without clearing waveform history.
    public func resetPeaksAndClips() {
        peakHoldL = displayPeakL
        peakHoldR = displayPeakR
        peakHoldSamplesRemainingL = peakHoldDurationSamples
        peakHoldSamplesRemainingR = peakHoldDurationSamples
        clippedL = false
        clippedR = false
        consecutiveFullScaleL = 0
        consecutiveFullScaleR = 0
        lufsAnalyzer.resetIntegrated()
    }

    @inline(__always)
    private func resetCurrentBucket() {
        bucketSampleCount = 0
        curMinL = 0
        curMaxL = 0
        curSumSqL = 0
        curMinR = 0
        curMaxR = 0
        curSumSqR = 0
        curClipped = false
    }

    // MARK: - Realtime Audio Ingestion (Zero Heap Allocations, Sub-Block Vectorized)

    /// Ingest interleaved Float32 samples.
    public func processInterleaved(_ samples: UnsafePointer<Float>, frameCount: Int, strideChannels: Int) {
        guard frameCount > 0, strideChannels > 0 else { return }
        let chunkSize = 256
        var offset = 0
        while offset < frameCount {
            let n = min(chunkSize, frameCount - offset)
            processInterleavedChunk(samples, startFrame: offset, count: n, strideChannels: strideChannels)
            offset += n
        }
    }

    /// Ingest non-interleaved planar Float32 buffers.
    public func processPlanar(
        _ channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount count: Int,
        frameCount: Int
    ) {
        guard frameCount > 0, count > 0 else { return }
        let leftBuf = channels[0]
        let rightBuf = count > 1 ? channels[1] : leftBuf
        let chunkSize = 256
        var offset = 0
        while offset < frameCount {
            let n = min(chunkSize, frameCount - offset)
            processPlanarChunk(left: leftBuf, right: rightBuf, startFrame: offset, count: n)
            offset += n
        }
    }

    /// Ingest non-interleaved planar Float32 stereo pointers directly (fast path for SPSC ring buffer drain).
    public func processPlanarStereo(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let chunkSize = 256
        var offset = 0
        while offset < frameCount {
            let n = min(chunkSize, frameCount - offset)
            processPlanarChunk(left: left, right: right, startFrame: offset, count: n)
            offset += n
        }
    }

    /// Convenience helper for Swift arrays (tests & generators).
    public func processStereoArrays(left: [Float], right: [Float]) {
        let total = min(left.count, right.count)
        guard total > 0 else { return }
        left.withUnsafeBufferPointer { lBuf in
            right.withUnsafeBufferPointer { rBuf in
                guard let lBase = lBuf.baseAddress, let rBase = rBuf.baseAddress else { return }
                let chunkSize = 256
                var offset = 0
                while offset < total {
                    let n = min(chunkSize, total - offset)
                    processPlanarChunk(left: lBase, right: rBase, startFrame: offset, count: n)
                    offset += n
                }
            }
        }
    }

    @inline(__always)
    private func sanitize(_ x: Float) -> Float {
        x.isFinite ? x : 0.0
    }

    @inline(__always)
    private func evaluateClip(absL: Float, absR: Float) -> (Bool, Bool) {
        let clipL: Bool
        if absL > overloadThreshold {
            consecutiveFullScaleL += 1
            clipL = true
        } else if absL >= fullScaleThreshold {
            consecutiveFullScaleL += 1
            clipL = consecutiveFullScaleL >= consecutiveFullScaleForClip
        } else {
            consecutiveFullScaleL = 0
            clipL = false
        }

        let clipR: Bool
        if absR > overloadThreshold {
            consecutiveFullScaleR += 1
            clipR = true
        } else if absR >= fullScaleThreshold {
            consecutiveFullScaleR += 1
            clipR = consecutiveFullScaleR >= consecutiveFullScaleForClip
        } else {
            consecutiveFullScaleR = 0
            clipR = false
        }

        return (clipL, clipR)
    }

    private func processInterleavedChunk(
        _ samples: UnsafePointer<Float>,
        startFrame: Int,
        count: Int,
        strideChannels: Int
    ) {
        var blockPeakL: Float = 0
        var blockPeakR: Float = 0
        var blockSumSqL: Double = 0
        var blockSumSqR: Double = 0
        var blockSumLR: Double = 0
        var blockClipL = false
        var blockClipR = false

        let isMono = (strideChannels == 1)
        var sIdx = scopeWriteIndex
        let sCap = scopeCapacity

        for i in 0..<count {
            let f = startFrame + i
            let l: Float
            let r: Float
            if isMono {
                let v = sanitize(samples[f])
                l = v
                r = v
            } else {
                let base = f * strideChannels
                l = sanitize(samples[base])
                r = sanitize(samples[base + 1])
            }

            let absL = abs(l)
            let absR = abs(r)
            if absL > blockPeakL { blockPeakL = absL }
            if absR > blockPeakR { blockPeakR = absR }
            let (sampleClipL, sampleClipR) = evaluateClip(absL: absL, absR: absR)
            if sampleClipL { blockClipL = true }
            if sampleClipR { blockClipR = true }

            let dl = Double(l)
            let dr = Double(r)
            blockSumSqL += dl * dl
            blockSumSqR += dr * dr
            blockSumLR += dl * dr
            lufsAnalyzer.ingestSample(left: dl, right: dr)

            scopeBufL[sIdx] = l
            scopeBufR[sIdx] = r
            sIdx += 1
            if sIdx == sCap { sIdx = 0 }

            accumulateWaveformSample(l: l, r: r, dl: dl, dr: dr, clipped: sampleClipL || sampleClipR)
        }

        scopeWriteIndex = sIdx
        applyBlockBallistics(
            count: count,
            blockPeakL: Double(blockPeakL),
            blockPeakR: Double(blockPeakR),
            blockSumSqL: blockSumSqL,
            blockSumSqR: blockSumSqR,
            blockSumLR: blockSumLR,
            blockClipL: blockClipL,
            blockClipR: blockClipR
        )
    }

    private func processPlanarChunk(
        left: UnsafePointer<Float>,
        right: UnsafePointer<Float>,
        startFrame: Int,
        count: Int
    ) {
        var blockPeakL: Float = 0
        var blockPeakR: Float = 0
        var blockSumSqL: Double = 0
        var blockSumSqR: Double = 0
        var blockSumLR: Double = 0
        var blockClipL = false
        var blockClipR = false

        var sIdx = scopeWriteIndex
        let sCap = scopeCapacity

        for i in 0..<count {
            let f = startFrame + i
            let l = sanitize(left[f])
            let r = sanitize(right[f])

            let absL = abs(l)
            let absR = abs(r)
            if absL > blockPeakL { blockPeakL = absL }
            if absR > blockPeakR { blockPeakR = absR }
            let (sampleClipL, sampleClipR) = evaluateClip(absL: absL, absR: absR)
            if sampleClipL { blockClipL = true }
            if sampleClipR { blockClipR = true }

            let dl = Double(l)
            let dr = Double(r)
            blockSumSqL += dl * dl
            blockSumSqR += dr * dr
            blockSumLR += dl * dr
            lufsAnalyzer.ingestSample(left: dl, right: dr)

            scopeBufL[sIdx] = l
            scopeBufR[sIdx] = r
            sIdx += 1
            if sIdx == sCap { sIdx = 0 }

            accumulateWaveformSample(l: l, r: r, dl: dl, dr: dr, clipped: sampleClipL || sampleClipR)
        }

        scopeWriteIndex = sIdx
        applyBlockBallistics(
            count: count,
            blockPeakL: Double(blockPeakL),
            blockPeakR: Double(blockPeakR),
            blockSumSqL: blockSumSqL,
            blockSumSqR: blockSumSqR,
            blockSumLR: blockSumLR,
            blockClipL: blockClipL,
            blockClipR: blockClipR
        )
    }

    @inline(__always)
    private func accumulateWaveformSample(l: Float, r: Float, dl: Double, dr: Double, clipped: Bool) {
        if bucketSampleCount == 0 {
            curMinL = l
            curMaxL = l
            curMinR = r
            curMaxR = r
        } else {
            if l < curMinL { curMinL = l }
            if l > curMaxL { curMaxL = l }
            if r < curMinR { curMinR = r }
            if r > curMaxR { curMaxR = r }
        }
        curSumSqL += dl * dl
        curSumSqR += dr * dr
        if clipped { curClipped = true }
        bucketSampleCount += 1

        if bucketSampleCount >= samplesPerColumn {
            let invN = 1.0 / Double(bucketSampleCount)
            let col = WaveformColumn(
                minL: curMinL,
                maxL: curMaxL,
                rmsL: Float(sqrt(curSumSqL * invN)),
                minR: curMinR,
                maxR: curMaxR,
                rmsR: Float(sqrt(curSumSqR * invN)),
                clipped: curClipped
            )
            columns[columnWriteIndex] = col
            columnWriteIndex += 1
            if columnWriteIndex >= historyCapacity {
                columnWriteIndex = 0
            }
            totalColumnsWritten &+= 1
            if col.peakCombined < 1e-4 {
                if consecutiveSilentColumns < historyCapacity {
                    consecutiveSilentColumns += 1
                }
            } else {
                consecutiveSilentColumns = 0
            }
            resetCurrentBucket()
        }
    }

    @inline(__always)
    private func applyBlockBallistics(
        count: Int,
        blockPeakL: Double,
        blockPeakR: Double,
        blockSumSqL: Double,
        blockSumSqR: Double,
        blockSumLR: Double,
        blockClipL: Bool,
        blockClipR: Bool
    ) {
        let dt = Double(count) / sampleRate
        let invCount = 1.0 / Double(count)

        let blockMSL = blockSumSqL * invCount
        let blockMSR = blockSumSqR * invCount
        let blockLR = blockSumLR * invCount

        // 1. Exponential RMS smoother (exact block update)
        let alphaRMS = 1.0 - exp(-dt / rmsTau)
        meanSquareL += alphaRMS * (blockMSL - meanSquareL)
        meanSquareR += alphaRMS * (blockMSR - meanSquareR)

        // 2. Peak meter ballistics
        let peakDecay = pow(10.0, -(peakDecayDBPerSec / 20.0) * dt)
        displayPeakL = max(blockPeakL, displayPeakL * peakDecay)
        displayPeakR = max(blockPeakR, displayPeakR * peakDecay)

        // 3. Peak hold
        let holdDecay = pow(10.0, -(peakHoldDecayDBPerSec / 20.0) * dt)
        if blockPeakL >= peakHoldL {
            peakHoldL = blockPeakL
            peakHoldSamplesRemainingL = peakHoldDurationSamples
        } else if peakHoldMode == .twoSeconds {
            if peakHoldSamplesRemainingL > count {
                peakHoldSamplesRemainingL -= count
            } else {
                peakHoldSamplesRemainingL = 0
                peakHoldL = max(displayPeakL, peakHoldL * holdDecay)
            }
        }

        if blockPeakR >= peakHoldR {
            peakHoldR = blockPeakR
            peakHoldSamplesRemainingR = peakHoldDurationSamples
        } else if peakHoldMode == .twoSeconds {
            if peakHoldSamplesRemainingR > count {
                peakHoldSamplesRemainingR -= count
            } else {
                peakHoldSamplesRemainingR = 0
                peakHoldR = max(displayPeakR, peakHoldR * holdDecay)
            }
        }

        // 4. Clip latch
        if blockClipL { clippedL = true }
        if blockClipR { clippedR = true }

        // 5. Phase correlation smoother
        let alphaCorr = 1.0 - exp(-dt / corrTau)
        corrNum += alphaCorr * (blockLR - corrNum)
        corrDenL += alphaCorr * (blockMSL - corrDenL)
        corrDenR += alphaCorr * (blockMSR - corrDenR)
    }

    // MARK: - Snapshot Generation (Mode-Aware, Minimal Work)

    public func snapshot(
        windowSeconds: Double = 5.0,
        maxColumns: Int = 360,
        includeWaveform: Bool = true,
        includeScope: Bool = true,
        displayHeadColumns: Double? = nil
    ) -> AudioMeterSnapshot {
        var outColumns: [WaveformColumn] = []
        var scrollFraction: Double = 0.0
        var scopeL: [Float] = []
        var scopeR: [Float] = []

        if includeWaveform {
            scrollFraction = fillWaveformColumns(
                into: &outColumns,
                windowSeconds: windowSeconds,
                maxColumns: maxColumns,
                displayHeadColumns: displayHeadColumns
            )
        }
        if includeScope {
            fillTriggeredOscilloscope(left: &scopeL, right: &scopeR)
        }

        let metrics = readMeterMetrics(includeLUFS: true)
        return AudioMeterSnapshot(
            left: metrics.left,
            right: metrics.right,
            stereoPeakDB: metrics.stereoPeakDB,
            stereoRMSDB: metrics.stereoRMSDB,
            stereoPeakHoldDB: metrics.stereoPeakHoldDB,
            crestFactorDB: metrics.crestFactorDB,
            momentaryLUFS: metrics.momentaryLUFS,
            shortTermLUFS: metrics.shortTermLUFS,
            integratedLUFS: metrics.integratedLUFS,
            correlation: metrics.correlation,
            waveformColumns: outColumns,
            scrollFraction: scrollFraction,
            scopeLeft: scopeL,
            scopeRight: scopeR,
            sampleRate: sampleRate,
            channelCount: channelCount,
            isSilent: metrics.isSilent
        )
    }

    /// Zero-allocation reusable buffer fill for 60 FPS native NSView rendering.
    public func fillRenderFrame(
        columns outColumns: inout [WaveformColumn],
        scopeLeft outScopeL: inout [Float],
        scopeRight outScopeR: inout [Float],
        windowSeconds: Double,
        maxColumns: Int,
        includeWaveform: Bool,
        includeScope: Bool,
        includeLUFS: Bool,
        displayHeadColumns: Double?
    ) -> (
        scrollFraction: Double,
        left: ChannelMeterState,
        right: ChannelMeterState,
        stereoPeakDB: Double,
        stereoRMSDB: Double,
        stereoPeakHoldDB: Double,
        crestFactorDB: Double,
        momentaryLUFS: Double,
        shortTermLUFS: Double,
        integratedLUFS: Double,
        correlation: Double,
        isSilent: Bool
    ) {
        let scrollFraction: Double
        if includeWaveform {
            scrollFraction = fillWaveformColumns(
                into: &outColumns,
                windowSeconds: windowSeconds,
                maxColumns: maxColumns,
                displayHeadColumns: displayHeadColumns
            )
        } else {
            outColumns.removeAll(keepingCapacity: true)
            scrollFraction = 0.0
        }

        if includeScope {
            fillTriggeredOscilloscope(left: &outScopeL, right: &outScopeR)
        } else {
            outScopeL.removeAll(keepingCapacity: true)
            outScopeR.removeAll(keepingCapacity: true)
        }

        let m = readMeterMetrics(includeLUFS: includeLUFS)
        return (
            scrollFraction,
            m.left,
            m.right,
            m.stereoPeakDB,
            m.stereoRMSDB,
            m.stereoPeakHoldDB,
            m.crestFactorDB,
            m.momentaryLUFS,
            m.shortTermLUFS,
            m.integratedLUFS,
            m.correlation,
            m.isSilent
        )
    }

    private func fillWaveformColumns(
        into outColumns: inout [WaveformColumn],
        windowSeconds: Double,
        maxColumns: Int,
        displayHeadColumns: Double?
    ) -> Double {
        let clampedWindow = max(0.5, min(Self.maxHistorySeconds, windowSeconds))
        let requestedRawColumns = min(historyCapacity - 12, max(1, Int((clampedWindow * actualColumnsPerSecond).rounded())))
        // Exact integer bin size so bins align to absolute column indices and NEVER morph/wiggle while scrolling
        let binSize = max(1, Int(ceil(Double(requestedRawColumns) / Double(max(32, maxColumns)))))
        let visibleBins = max(1, requestedRawColumns / binSize)

        let latestCompletedHead = Double(totalColumnsWritten)
        let effectiveHead: Double
        if let requestedHead = displayHeadColumns {
            let maxSafeLag = Double(max(0, historyCapacity - requestedRawColumns - binSize * 3))
            let minSafeHead = max(0.0, latestCompletedHead - maxSafeLag)
            effectiveHead = max(minSafeHead, min(latestCompletedHead, requestedHead))
        } else {
            effectiveHead = exactAudioColumnHead
        }

        let headInBins = effectiveHead / Double(binSize)
        let anchorBin = Int64(floor(headInBins))
        let scrollFraction = min(0.9999, max(0.0, headInBins - Double(anchorBin)))

        let exportBins = visibleBins + 2
        outColumns.removeAll(keepingCapacity: true)
        if outColumns.capacity < exportBins {
            outColumns.reserveCapacity(exportBins)
        }

        let newestWrittenCol = Int64(totalColumnsWritten)
        let oldestValidCol = max(Int64(0), newestWrittenCol - Int64(historyCapacity))

        for outIdx in 0..<exportBins {
            let binsFromRight = Int64((exportBins - 1) - outIdx)
            let targetBin = anchorBin - 1 - binsFromRight
            let startCol = targetBin * Int64(binSize)
            let endCol = startCol + Int64(binSize)

            if startCol < oldestValidCol || endCol > newestWrittenCol || startCol < 0 {
                outColumns.append(.silence)
                continue
            }

            if binSize == 1 {
                let ringIdx = Int(startCol % Int64(historyCapacity))
                outColumns.append(columns[ringIdx])
            } else {
                var minL: Float = 0
                var maxL: Float = 0
                var sumSqRmsL: Float = 0
                var minR: Float = 0
                var maxR: Float = 0
                var sumSqRmsR: Float = 0
                var clip = false
                var first = true

                for absCol in startCol..<endCol {
                    let ringIdx = Int(absCol % Int64(historyCapacity))
                    let c = columns[ringIdx]
                    if first {
                        minL = c.minL
                        maxL = c.maxL
                        minR = c.minR
                        maxR = c.maxR
                        first = false
                    } else {
                        if c.minL < minL { minL = c.minL }
                        if c.maxL > maxL { maxL = c.maxL }
                        if c.minR < minR { minR = c.minR }
                        if c.maxR > maxR { maxR = c.maxR }
                    }
                    sumSqRmsL += c.rmsL * c.rmsL
                    sumSqRmsR += c.rmsR * c.rmsR
                    if c.clipped { clip = true }
                }
                let invSpan = 1.0 / Float(binSize)
                outColumns.append(
                    WaveformColumn(
                        minL: minL,
                        maxL: maxL,
                        rmsL: sqrt(sumSqRmsL * invSpan),
                        minR: minR,
                        maxR: maxR,
                        rmsR: sqrt(sumSqRmsR * invSpan),
                        clipped: clip
                    )
                )
            }
        }
        return scrollFraction
    }

    private func readMeterMetrics(includeLUFS: Bool) -> (
        left: ChannelMeterState,
        right: ChannelMeterState,
        stereoPeakDB: Double,
        stereoRMSDB: Double,
        stereoPeakHoldDB: Double,
        crestFactorDB: Double,
        momentaryLUFS: Double,
        shortTermLUFS: Double,
        integratedLUFS: Double,
        correlation: Double,
        isSilent: Bool
    ) {
        let peakDBL = AudioMeterMath.linearToDB(displayPeakL)
        let peakDBR = AudioMeterMath.linearToDB(displayPeakR)
        let rmsDBL = AudioMeterMath.linearToDB(sqrt(max(0.0, meanSquareL)))
        let rmsDBR = AudioMeterMath.linearToDB(sqrt(max(0.0, meanSquareR)))
        let holdDBL = AudioMeterMath.linearToDB(peakHoldL)
        let holdDBR = AudioMeterMath.linearToDB(peakHoldR)

        let stereoPeakDB = max(peakDBL, peakDBR)
        let stereoRMSLinear = sqrt(max(0.0, 0.5 * (meanSquareL + meanSquareR)))
        let stereoRMSDB = AudioMeterMath.linearToDB(stereoRMSLinear)
        let stereoHoldDB = max(holdDBL, holdDBR)

        let crest: Double = (stereoPeakDB > -85.0 && stereoRMSDB > -85.0)
            ? max(0.0, stereoPeakDB - stereoRMSDB)
            : 0.0

        let denom = sqrt(max(0.0, corrDenL * corrDenR))
        let correlation: Double = denom > 1e-10
            ? max(-1.0, min(1.0, corrNum / denom))
            : 0.0

        let isSilent = stereoPeakDB <= -72.0 && stereoRMSDB <= -72.0
        let lufs = includeLUFS
            ? lufsAnalyzer.readMetrics()
            : (momentary: LUFSAnalyzer.floorLUFS, shortTerm: LUFSAnalyzer.floorLUFS, integrated: LUFSAnalyzer.floorLUFS)

        return (
            ChannelMeterState(peakDB: peakDBL, rmsDB: rmsDBL, peakHoldDB: holdDBL, clipped: clippedL),
            ChannelMeterState(peakDB: peakDBR, rmsDB: rmsDBR, peakHoldDB: holdDBR, clipped: clippedR),
            stereoPeakDB,
            stereoRMSDB,
            stereoHoldDB,
            crest,
            lufs.momentary,
            lufs.shortTerm,
            lufs.integrated,
            correlation,
            isSilent
        )
    }

    private func fillTriggeredOscilloscope(left outL: inout [Float], right outR: inout [Float]) {
        let searchSpan = min(scopeCapacity - scopeWindowSize - 2, scopeWindowSize * 2)
        let latestStartOffset = scopeCapacity - scopeWindowSize
        let earliestStartOffset = max(1, latestStartOffset - searchSpan)

        let armThreshold: Float = -0.005
        var chosenOffset = latestStartOffset
        var armed = false

        var foundOffset: Int?
        for offset in earliestStartOffset...latestStartOffset {
            let prevIdx = (scopeWriteIndex + offset - 1) % scopeCapacity
            let curIdx = (scopeWriteIndex + offset) % scopeCapacity
            let prevMono = 0.5 * (scopeBufL[prevIdx] + scopeBufR[prevIdx])
            let curMono = 0.5 * (scopeBufL[curIdx] + scopeBufR[curIdx])
            if prevMono <= armThreshold {
                armed = true
            }
            if armed && prevMono <= 0.0 && curMono > 0.0 {
                foundOffset = offset
            }
        }
        if let found = foundOffset {
            chosenOffset = found
        }

        outL.removeAll(keepingCapacity: true)
        outR.removeAll(keepingCapacity: true)
        if outL.capacity < scopeWindowSize { outL.reserveCapacity(scopeWindowSize) }
        if outR.capacity < scopeWindowSize { outR.reserveCapacity(scopeWindowSize) }
        for i in 0..<scopeWindowSize {
            let idx = (scopeWriteIndex + chosenOffset + i) % scopeCapacity
            outL.append(scopeBufL[idx])
            outR.append(scopeBufR[idx])
        }
    }
}
