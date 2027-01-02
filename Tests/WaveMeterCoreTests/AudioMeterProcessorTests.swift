import XCTest
@testable import WaveMeterCore

final class AudioMeterProcessorTests: XCTestCase {
    func testFullScaleSinePeakAndRMSAccuracy() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        // Generate 2 seconds of 1 kHz sine at 0 dBFS peak (amplitude 1.0 -> RMS = 1/sqrt(2) = -3.0103 dBFS)
        let frames = Int(sr * 2.0)
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let s = Float(sin(2.0 * .pi * 1000.0 * Double(i) / sr))
            left[i] = s
            right[i] = s
        }

        processor.processStereoArrays(left: left, right: right)
        let snap = processor.snapshot(windowSeconds: 2.0, maxColumns: 240)

        XCTAssertEqual(snap.left.peakDB, 0.0, accuracy: 0.15)
        XCTAssertEqual(snap.right.peakDB, 0.0, accuracy: 0.15)
        XCTAssertEqual(snap.left.rmsDB, -3.01, accuracy: 0.15)
        XCTAssertEqual(snap.stereoRMSDB, -3.01, accuracy: 0.15)
        XCTAssertEqual(snap.crestFactorDB, 3.01, accuracy: 0.25)
        // Clean 0 dBFS sine touches 1.0 on at most 1 sample per peak -> must NOT false-trigger DAW clip
        XCTAssertFalse(snap.left.clipped)
        XCTAssertFalse(snap.right.clipped)
        XCTAssertEqual(snap.correlation, 1.0, accuracy: 0.02)
        XCTAssertFalse(snap.isSilent)
    }

    func testPhaseCorrelationInvertedStereo() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        let frames = Int(sr * 1.5)
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let s = Float(0.5 * sin(2.0 * .pi * 440.0 * Double(i) / sr))
            left[i] = s
            right[i] = -s
        }

        processor.processStereoArrays(left: left, right: right)
        let snap = processor.snapshot(windowSeconds: 2.0)

        XCTAssertEqual(snap.correlation, -1.0, accuracy: 0.02)
        XCTAssertFalse(snap.left.clipped)
        XCTAssertEqual(snap.left.peakDB, -6.02, accuracy: 0.15)
    }

    func testClipAndPeakHoldReset() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        processor.peakHoldMode = .infinite

        let loud = [Float](repeating: 1.0, count: 4800)
        processor.processStereoArrays(left: loud, right: loud)
        let before = processor.snapshot()
        XCTAssertTrue(before.left.clipped)
        XCTAssertEqual(before.left.peakHoldDB, 0.0, accuracy: 0.1)

        // Feed silence
        let silence = [Float](repeating: 0.0, count: Int(sr * 3.0))
        processor.processStereoArrays(left: silence, right: silence)
        let held = processor.snapshot()
        XCTAssertTrue(held.left.clipped)
        XCTAssertEqual(held.left.peakHoldDB, 0.0, accuracy: 0.1)

        processor.resetPeaksAndClips()
        let after = processor.snapshot()
        XCTAssertFalse(after.left.clipped)
        XCTAssertLessThan(after.left.peakHoldDB, -40.0)
    }

    func testScrollingWaveformHistoryAndDownsampling() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        // Feed 1 second of 0.25 amplitude followed by 1 second of 0.75 amplitude
        let oneSec = Int(sr)
        let low = [Float](repeating: 0.25, count: oneSec)
        let high = [Float](repeating: 0.75, count: oneSec)
        processor.processStereoArrays(left: low, right: low)
        processor.processStereoArrays(left: high, right: high)

        let snap = processor.snapshot(windowSeconds: 2.0, maxColumns: 240)
        XCTAssertEqual(snap.waveformColumns.count, 242)

        // First half should be ~0.25, second half should be ~0.75
        let firstQuarter = snap.waveformColumns[40]
        let lastQuarter = snap.waveformColumns[200]
        XCTAssertEqual(firstQuarter.maxL, 0.25, accuracy: 0.02)
        XCTAssertEqual(lastQuarter.maxL, 0.75, accuracy: 0.02)
    }

    func testOscilloscopeRisingZeroCrossingLock() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        let frames = 8192
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let s = Float(0.8 * sin(2.0 * .pi * 240.0 * Double(i) / sr + 1.23))
            left[i] = s
            right[i] = s
        }
        processor.processStereoArrays(left: left, right: right)
        let snap = processor.snapshot()

        XCTAssertEqual(snap.scopeLeft.count, processor.scopeWindowSize)
        // Triggered start should be right after a rising zero-crossing (small positive value, increasing)
        XCTAssertGreaterThan(snap.scopeLeft[0], 0.0)
        XCTAssertLessThan(snap.scopeLeft[0], 0.15)
        XCTAssertGreaterThan(snap.scopeLeft[1], snap.scopeLeft[0])
    }

    func testInterleavedAndPlanarEquivalence() {
        let sr = 48000.0
        let pInterleaved = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        let pPlanar = AudioMeterProcessor(sampleRate: sr, channelCount: 2)

        let frames = 24000
        var interleaved = [Float](repeating: 0, count: frames * 2)
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)

        for i in 0..<frames {
            let l = Float(0.6 * sin(2.0 * .pi * 300.0 * Double(i) / sr))
            let r = Float(0.3 * cos(2.0 * .pi * 500.0 * Double(i) / sr))
            left[i] = l
            right[i] = r
            interleaved[i * 2] = l
            interleaved[i * 2 + 1] = r
        }

        interleaved.withUnsafeBufferPointer { buf in
            pInterleaved.processInterleaved(buf.baseAddress!, frameCount: frames, strideChannels: 2)
        }
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                let ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { ptrArray in
                    pPlanar.processPlanar(ptrArray.baseAddress!, channelCount: 2, frameCount: frames)
                }
            }
        }

        let snapA = pInterleaved.snapshot(windowSeconds: 2.0)
        let snapB = pPlanar.snapshot(windowSeconds: 2.0)
        XCTAssertEqual(snapA.left.peakDB, snapB.left.peakDB, accuracy: 0.001)
        XCTAssertEqual(snapA.right.rmsDB, snapB.right.rmsDB, accuracy: 0.001)
        XCTAssertEqual(snapA.correlation, snapB.correlation, accuracy: 0.001)
    }

    func testSilentIdleDetectionAndModeAwareSnapshot() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        XCTAssertTrue(processor.isWindowFullySilent(windowSeconds: 2.0))

        let tone = [Float](repeating: 0.5, count: 4800)
        processor.processStereoArrays(left: tone, right: tone)
        XCTAssertFalse(processor.isWindowFullySilent(windowSeconds: 2.0))

        let waveOnly = processor.snapshot(windowSeconds: 2.0, includeWaveform: true, includeScope: false)
        XCTAssertFalse(waveOnly.waveformColumns.isEmpty)
        XCTAssertTrue(waveOnly.scopeLeft.isEmpty)

        let scopeOnly = processor.snapshot(windowSeconds: 2.0, includeWaveform: false, includeScope: true)
        XCTAssertTrue(scopeOnly.waveformColumns.isEmpty)
        XCTAssertEqual(scopeOnly.scopeLeft.count, processor.scopeWindowSize)

        // Feed 3.0s of silence -> meter decays below -62 dBFS and window becomes fully silent again
        let silence = [Float](repeating: 0.0, count: Int(sr * 3.0))
        processor.processStereoArrays(left: silence, right: silence)
        XCTAssertTrue(processor.isWindowFullySilent(windowSeconds: 2.0))
    }

    func testCapturedWaveformBinsStayImmutableWhileScrolling() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        // Record a distinct transient impulse of amplitude 0.82 followed by silence
        let impulse = [Float](repeating: 0.82, count: 800)
        processor.processStereoArrays(left: impulse, right: impulse)
        let pad = [Float](repeating: 0.0, count: 800 * 12)
        processor.processStereoArrays(left: pad, right: pad)

        // Advance time in odd sample chunks across 5s, 10s, and 30s windows:
        // the captured transient's peak must NEVER morph or oscillate.
        for window in [5.0, 10.0, 30.0] {
            var previousMax: Float?
            for _ in 0..<12 {
                let smallSilence = [Float](repeating: 0.0, count: 512)
                processor.processStereoArrays(left: smallSilence, right: smallSilence)
                let snap = processor.snapshot(windowSeconds: window, maxColumns: 300)
                let observedPeak = snap.waveformColumns.map(\.maxL).max() ?? 0
                XCTAssertEqual(observedPeak, 0.82, accuracy: 0.001, "Peak morphed in \(window)s mode")
                if let prev = previousMax {
                    XCTAssertEqual(observedPeak, prev, accuracy: 0.0001)
                }
                previousMax = observedPeak
            }
        }
    }

    func testLUFSBS1770CalibrationAndReset() {
        // EBU Tech 3341 reference: 1 kHz stereo sine at -23 dBFS peak -> -23.0 LUFS (±0.15 LU)
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)
        let amp = Float(pow(10.0, -23.0 / 20.0))
        let frames = Int(sr * 4.0) // 4 seconds to populate M (400ms), S (3s), and I
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let s = amp * Float(sin(2.0 * .pi * 1000.0 * Double(i) / sr))
            left[i] = s
            right[i] = s
        }

        processor.processStereoArrays(left: left, right: right)
        let snap = processor.snapshot()
        // Exact ITU-R BS.1770-4 / libebur128 / LUFSBar parity (±0.05 LU)
        XCTAssertEqual(snap.momentaryLUFS, -23.0, accuracy: 0.05)
        XCTAssertEqual(snap.shortTermLUFS, -23.0, accuracy: 0.05)
        XCTAssertEqual(snap.integratedLUFS, -23.0, accuracy: 0.05)

        // Reset peaks & clips also resets Integrated LUFS
        processor.resetPeaksAndClips()
        let afterReset = processor.snapshot()
        XCTAssertLessThanOrEqual(afterReset.integratedLUFS, -70.0)
    }

    func testSPSCRingBufferWrapAroundZeroDrops() {
        let ring = StereoAudioRingBuffer(minimumCapacity: 1024)
        var writtenTotal = 0
        var drainedL: [Float] = []
        var drainedR: [Float] = []

        // Write and drain across multiple wrap-around cycles (512-frame chunks across a 1024-frame ring)
        for cycle in 0..<8 {
            let count = 300
            var interleaved = [Float](repeating: 0, count: count * 2)
            for i in 0..<count {
                let sampleIndex = Float(cycle * count + i)
                interleaved[i * 2] = sampleIndex
                interleaved[i * 2 + 1] = -sampleIndex
            }
            interleaved.withUnsafeBufferPointer { ptr in
                ring.writeInterleaved(ptr.baseAddress!, frameCount: count, strideChannels: 2)
            }
            writtenTotal += count

            ring.drain { l, r, n in
                for i in 0..<n {
                    drainedL.append(l[i])
                    drainedR.append(r[i])
                }
            }
        }

        XCTAssertEqual(drainedL.count, writtenTotal)
        XCTAssertEqual(drainedR.count, writtenTotal)
        for i in 0..<writtenTotal {
            XCTAssertEqual(drainedL[i], Float(i))
            XCTAssertEqual(drainedR[i], -Float(i))
        }
    }

    func testAdaptiveJitterEstimatorRespondsToHardwareBurstSize() {
        var est = AdaptiveJitterEstimator()
        var t = 1.0

        // Steady 10.67ms callbacks (512 frames @ 48 kHz) -> tight ~28ms cushion
        for _ in 0..<40 {
            est.recordArrival(at: t)
            t += 0.01067
        }
        let wiredCushion = est.recommendedCushionSeconds
        XCTAssertGreaterThanOrEqual(wiredCushion, 0.022)
        XCTAssertLessThan(wiredCushion, 0.035)

        // Sudden 50ms Bluetooth / Process Tap bursts -> quickly expands to cover burst (~70-90ms)
        for _ in 0..<10 {
            est.recordArrival(at: t)
            t += 0.050
        }
        let burstCushion = est.recommendedCushionSeconds
        XCTAssertGreaterThan(burstCushion, 0.070)
        XCTAssertLessThanOrEqual(burstCushion, AdaptiveJitterEstimator.maxCushionSeconds)

        // Returns to steady 10.67ms -> slowly tightens back down over ~25 seconds
        for _ in 0..<2500 {
            est.recordArrival(at: t)
            t += 0.01067
        }
        XCTAssertLessThan(est.recommendedCushionSeconds, 0.035)
    }

    func testDAWClipRuleConsecutiveAndOverload() {
        let sr = 48000.0
        let processor = AudioMeterProcessor(sampleRate: sr, channelCount: 2)

        // Two consecutive samples at 1.0 (0.0 dBFS) should NOT trigger clip
        let twoFullScale: [Float] = [0.0, 1.0, 1.0, 0.0, 0.999, 0.999, 0.999, 0.0]
        processor.processStereoArrays(left: twoFullScale, right: twoFullScale)
        XCTAssertFalse(processor.snapshot().left.clipped)

        // Three consecutive samples at 1.0 (flat-top digital clip) MUST trigger clip
        let threeFullScale: [Float] = [0.0, 1.0, 1.0, 1.0, 0.0]
        processor.processStereoArrays(left: threeFullScale, right: [0, 0, 0, 0, 0])
        let afterFlatTop = processor.snapshot()
        XCTAssertTrue(afterFlatTop.left.clipped)
        XCTAssertFalse(afterFlatTop.right.clipped)

        // Single float overload sample (> +0.01 dBFS) on right channel MUST trigger clip immediately
        processor.resetPeaksAndClips()
        let overload: [Float] = [0.0, 1.02, 0.0]
        processor.processStereoArrays(left: [0, 0, 0], right: overload)
        let afterOverload = processor.snapshot()
        XCTAssertFalse(afterOverload.left.clipped)
        XCTAssertTrue(afterOverload.right.clipped)
    }

    func testMultiChannelInterleavedRoutingUnityAndPair() {
        // Simulate a 6-channel audio interface (e.g. Audient iD14):
        // Out 1-2 has 0.10 / -0.10, Out 3-4 has 0.50 / -0.25, Out 5-6 is silent.
        let frames = 64
        var sixCh = [Float](repeating: 0, count: frames * 6)
        for f in 0..<frames {
            let base = f * 6
            sixCh[base + 0] = 0.10
            sixCh[base + 1] = -0.10
            sixCh[base + 2] = 0.50
            sixCh[base + 3] = -0.25
        }

        // 1. All pairs unity sum: L = 0.10 + 0.50 = 0.60, R = -0.10 + -0.25 = -0.35
        let ringAll = StereoAudioRingBuffer(minimumCapacity: 1024)
        sixCh.withUnsafeBufferPointer { ptr in
            ringAll.writeInterleaved(ptr.baseAddress!, frameCount: frames, strideChannels: 6, routing: .allPairsUnity)
        }
        var drainedAllL: [Float] = []
        var drainedAllR: [Float] = []
        ringAll.drain { l, r, n in
            for i in 0..<n {
                drainedAllL.append(l[i])
                drainedAllR.append(r[i])
            }
        }
        XCTAssertEqual(drainedAllL.count, frames)
        XCTAssertEqual(drainedAllL[0], 0.60, accuracy: 0.0001)
        XCTAssertEqual(drainedAllR[0], -0.35, accuracy: 0.0001)

        // 2. Isolated Out 3-4 stereo pair (leftIndex: 2): L = 0.50, R = -0.25
        let ringPair = StereoAudioRingBuffer(minimumCapacity: 1024)
        sixCh.withUnsafeBufferPointer { ptr in
            ringPair.writeInterleaved(ptr.baseAddress!, frameCount: frames, strideChannels: 6, routing: .stereoPair(leftIndex: 2))
        }
        var drainedPairL: [Float] = []
        var drainedPairR: [Float] = []
        ringPair.drain { l, r, n in
            for i in 0..<n {
                drainedPairL.append(l[i])
                drainedPairR.append(r[i])
            }
        }
        XCTAssertEqual(drainedPairL.count, frames)
        XCTAssertEqual(drainedPairL[0], 0.50, accuracy: 0.0001)
        XCTAssertEqual(drainedPairR[0], -0.25, accuracy: 0.0001)
    }
}
