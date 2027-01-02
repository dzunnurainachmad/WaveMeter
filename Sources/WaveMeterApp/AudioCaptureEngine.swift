import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import QuartzCore
import WaveMeterCore
import os

/// Audio input source selectable in WaveMeter.
public enum AudioSource: Hashable, Identifiable {
    case systemAudio
    case inputDevice(uid: String, name: String, deviceID: AudioDeviceID)
    case testSignal

    public var id: String {
        switch self {
        case .systemAudio:
            return "system_audio"
        case .inputDevice(let uid, _, _):
            return "input_\(uid)"
        case .testSignal:
            return "test_signal"
        }
    }

    public var displayName: String {
        switch self {
        case .systemAudio:
            return "System Audio (Mac)"
        case .inputDevice(_, let name, _):
            return name
        case .testSignal:
            return "Demo Test Signal"
        }
    }

    public var isSystemAudio: Bool {
        if case .systemAudio = self { return true }
        return false
    }
}

public enum CaptureStatus: Equatable {
    case idle
    case running(sampleRate: Double, channels: Int)
    case permissionDenied(String)
    case error(String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Decouples CoreAudio realtime IOProc from DSP/UI via an SPSC ring buffer.
/// The audio thread ONLY writes raw samples into the ring buffer and NEVER drops frames due to UI snapshot reads.
private final class RealtimeProcessorBox: @unchecked Sendable {
    private let ringBuffer = StereoAudioRingBuffer(minimumCapacity: 131_072)

    private struct ConfigState {
        var tapBufferIndex: Int?
        var channelRouting: StereoChannelRouting = .allPairsUnity
        var jitterEstimator = AdaptiveJitterEstimator()
    }
    private let configLock = OSAllocatedUnfairLock(initialState: ConfigState(tapBufferIndex: nil))

    // Consumer-side DSP processor (drained on main/UI cadence or background keep-alive; never contended by IOProc)
    private let processorLock = OSAllocatedUnfairLock(
        initialState: AudioMeterProcessor(sampleRate: 48000, channelCount: 2)
    )

    init(sampleRate: Double, channelCount: Int) {
        processorLock.withLock { proc in
            proc.reconfigure(sampleRate: sampleRate, channelCount: channelCount)
        }
    }

    func reconfigure(sampleRate: Double, channelCount: Int, tapBufferIndex: Int? = nil) {
        configLock.withLock {
            $0.tapBufferIndex = tapBufferIndex
            $0.jitterEstimator.reset()
        }
        ringBuffer.clear()
        processorLock.withLock { proc in
            proc.reconfigure(sampleRate: sampleRate, channelCount: channelCount)
        }
    }

    func setPeakHoldMode(_ mode: PeakHoldMode) {
        processorLock.withLock { $0.peakHoldMode = mode }
    }

    func setChannelRouting(_ routing: StereoChannelRouting) {
        configLock.withLock { $0.channelRouting = routing }
    }

    func resetAll() {
        ringBuffer.clear()
        processorLock.withLock { $0.reset() }
    }

    func resetPeaksAndClips() {
        processorLock.withLock { $0.resetPeaksAndClips() }
    }

    /// Drains all buffered CoreAudio samples into the DSP processor. Zero contention with audio thread.
    @discardableResult
    func drainAudio() -> Int {
        processorLock.withLock { proc in
            ringBuffer.drain { left, right, count in
                proc.processPlanarStereo(left: left, right: right, frameCount: count)
            }
        }
    }

    /// Drains pending audio, checks silent state, and returns current audio head, exact column rate, and adaptive cushion.
    func drainAndPollState(windowSeconds: Double) -> (isFullySilent: Bool, audioHead: Double, columnsPerSecond: Double, recommendedCushionSeconds: Double) {
        let cushion = configLock.withLock { $0.jitterEstimator.recommendedCushionSeconds }
        return processorLock.withLock { proc in
            ringBuffer.drain { left, right, count in
                proc.processPlanarStereo(left: left, right: right, frameCount: count)
            }
            return (proc.isWindowFullySilent(windowSeconds: windowSeconds), proc.exactAudioColumnHead, proc.actualColumnsPerSecond, cushion)
        }
    }

    /// Zero-allocation frame fill into caller-owned reusable arrays for native NSView rendering.
    func fillRenderFrame(
        columns: inout [WaveformColumn],
        scopeLeft: inout [Float],
        scopeRight: inout [Float],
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
        processorLock.withLockUnchecked { proc in
            proc.fillRenderFrame(
                columns: &columns,
                scopeLeft: &scopeLeft,
                scopeRight: &scopeRight,
                windowSeconds: windowSeconds,
                maxColumns: maxColumns,
                includeWaveform: includeWaveform,
                includeScope: includeScope,
                includeLUFS: includeLUFS,
                displayHeadColumns: displayHeadColumns
            )
        }
    }

    func readSnapshot(
        windowSeconds: Double,
        maxColumns: Int,
        includeWaveform: Bool,
        includeScope: Bool,
        displayHeadColumns: Double? = nil
    ) -> (AudioMeterSnapshot, Double) {
        processorLock.withLock { proc in
            let audioHead = proc.exactAudioColumnHead
            let snap = proc.snapshot(
                windowSeconds: windowSeconds,
                maxColumns: maxColumns,
                includeWaveform: includeWaveform,
                includeScope: includeScope,
                displayHeadColumns: displayHeadColumns
            )
            return (snap, audioHead)
        }
    }

    func exactAudioColumnHead() -> Double {
        processorLock.withLock { $0.exactAudioColumnHead }
    }

    func isWindowFullySilent(windowSeconds: Double) -> Bool {
        processorLock.withLock { $0.isWindowFullySilent(windowSeconds: windowSeconds) }
    }

    func processStereoBuffers(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        let now = CACurrentMediaTime()
        configLock.withLock { $0.jitterEstimator.recordArrival(at: now) }
        ringBuffer.writePlanar(left: left, right: right, frameCount: frameCount)
    }

    /// Realtime-safe audio ingestion from CoreAudio AudioBufferList.
    /// Zero heap allocations and ZERO dropped buffers from UI lock contention.
    func processBufferList(_ bufferListPointer: UnsafePointer<AudioBufferList>) {
        let now = CACurrentMediaTime()
        let (targetIdx, routing) = configLock.withLock { state -> (Int?, StereoChannelRouting) in
            state.jitterEstimator.recordArrival(at: now)
            return (state.tapBufferIndex, state.channelRouting)
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPointer))
        guard !bufferList.isEmpty else { return }

        if let targetIdx, targetIdx < bufferList.count {
            let buf = bufferList[targetIdx]
            guard let mData = buf.mData, buf.mDataByteSize > 0, buf.mNumberChannels > 0 else { return }
            let channels = Int(buf.mNumberChannels)
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = totalFloats / channels
            guard frameCount > 0 else { return }
            ringBuffer.writeInterleaved(
                mData.assumingMemoryBound(to: Float.self),
                frameCount: frameCount,
                strideChannels: channels,
                routing: routing
            )
            return
        }

        if bufferList.count == 1 {
            let buf = bufferList[0]
            guard let mData = buf.mData, buf.mDataByteSize > 0, buf.mNumberChannels > 0 else { return }
            let channels = Int(buf.mNumberChannels)
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = totalFloats / channels
            guard frameCount > 0 else { return }
            ringBuffer.writeInterleaved(
                mData.assumingMemoryBound(to: Float.self),
                frameCount: frameCount,
                strideChannels: channels,
                routing: routing
            )
            return
        }

        var multiChannelIdx: Int?
        for i in 0..<bufferList.count {
            if bufferList[i].mNumberChannels >= 2 {
                multiChannelIdx = i
            }
        }
        if let idx = multiChannelIdx {
            let buf = bufferList[idx]
            guard let mData = buf.mData, buf.mDataByteSize > 0 else { return }
            let channels = Int(buf.mNumberChannels)
            let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frameCount = totalFloats / channels
            guard frameCount > 0 else { return }
            ringBuffer.writeInterleaved(
                mData.assumingMemoryBound(to: Float.self),
                frameCount: frameCount,
                strideChannels: channels,
                routing: routing
            )
            return
        }

        // Planar non-interleaved buffers
        let buf0 = bufferList[0]
        guard let d0 = buf0.mData, buf0.mDataByteSize > 0 else { return }
        let frames0 = Int(buf0.mDataByteSize) / MemoryLayout<Float>.size
        guard frames0 > 0 else { return }
        let p0 = d0.assumingMemoryBound(to: Float.self)

        if bufferList.count >= 2 {
            let pairLeft: Int
            switch routing {
            case .allPairsUnity:
                pairLeft = 0
            case .stereoPair(let leftIdx):
                pairLeft = (leftIdx + 1 < bufferList.count) ? leftIdx : 0
            }
            if let dL = bufferList[pairLeft].mData,
               let dR = bufferList[pairLeft + 1].mData,
               bufferList[pairLeft].mDataByteSize > 0,
               bufferList[pairLeft + 1].mDataByteSize > 0 {
                let framesL = Int(bufferList[pairLeft].mDataByteSize) / MemoryLayout<Float>.size
                let framesR = Int(bufferList[pairLeft + 1].mDataByteSize) / MemoryLayout<Float>.size
                let frameCount = min(framesL, framesR)
                guard frameCount > 0 else { return }
                ringBuffer.writePlanar(
                    left: dL.assumingMemoryBound(to: Float.self),
                    right: dR.assumingMemoryBound(to: Float.self),
                    frameCount: frameCount
                )
            }
        } else {
            ringBuffer.writePlanar(left: p0, right: p0, frameCount: frames0)
        }
    }
}

/// Manages CoreAudio System Audio Process Tap (macOS 14.2+), hardware/virtual audio input devices,
/// and a built-in stereo test signal generator.
final class AudioCaptureEngine {
    private let processorBox = RealtimeProcessorBox(sampleRate: 48000, channelCount: 2)
    private let ioQueue = DispatchQueue(label: "com.local.wavemeter.audio-io", qos: .userInteractive)

    // System Audio Tap resources
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown

    // Active IOProc state
    private var activeDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?

    // Demo test signal generator
    private var testSignalTimer: DispatchSourceTimer?
    private var testSampleIndex: UInt64 = 0
    private var testKickPhase: Double = 0.0
    private var testBufL = [Float](repeating: 0, count: 800)
    private var testBufR = [Float](repeating: 0, count: 800)

    // Hardware listeners
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?

    private(set) var currentSource: AudioSource = .systemAudio
    private(set) var isRunning = false
    private(set) var activeSampleRate: Double = 48000
    private(set) var activeChannels: Int = 2

    var onStatusChange: ((CaptureStatus) -> Void)?
    var onDevicesChanged: (([AudioSource]) -> Void)?

    init() {
        installHardwareListeners()
    }

    deinit {
        stop()
        removeHardwareListeners()
    }

    // MARK: - Public API

    @discardableResult
    func drainAudio() -> Int {
        processorBox.drainAudio()
    }

    func drainAndPollState(windowSeconds: Double) -> (isFullySilent: Bool, audioHead: Double, columnsPerSecond: Double, recommendedCushionSeconds: Double) {
        processorBox.drainAndPollState(windowSeconds: windowSeconds)
    }

    func fillRenderFrame(
        columns: inout [WaveformColumn],
        scopeLeft: inout [Float],
        scopeRight: inout [Float],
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
        processorBox.fillRenderFrame(
            columns: &columns,
            scopeLeft: &scopeLeft,
            scopeRight: &scopeRight,
            windowSeconds: windowSeconds,
            maxColumns: maxColumns,
            includeWaveform: includeWaveform,
            includeScope: includeScope,
            includeLUFS: includeLUFS,
            displayHeadColumns: displayHeadColumns
        )
    }

    func readSnapshot(
        windowSeconds: Double,
        maxColumns: Int = 300,
        includeWaveform: Bool = true,
        includeScope: Bool = true,
        displayHeadColumns: Double? = nil
    ) -> (AudioMeterSnapshot, Double) {
        processorBox.readSnapshot(
            windowSeconds: windowSeconds,
            maxColumns: maxColumns,
            includeWaveform: includeWaveform,
            includeScope: includeScope,
            displayHeadColumns: displayHeadColumns
        )
    }

    func exactAudioColumnHead() -> Double {
        processorBox.exactAudioColumnHead()
    }

    func isWindowFullySilent(windowSeconds: Double) -> Bool {
        processorBox.isWindowFullySilent(windowSeconds: windowSeconds)
    }

    func setPeakHoldMode(_ mode: PeakHoldMode) {
        processorBox.setPeakHoldMode(mode)
    }

    func setChannelRouting(_ routing: StereoChannelRouting) {
        processorBox.setChannelRouting(routing)
    }

    func resetAll() {
        processorBox.resetAll()
    }

    func resetPeaksAndClips() {
        processorBox.resetPeaksAndClips()
    }

    func availableSources() -> [AudioSource] {
        var list: [AudioSource] = []
        if #available(macOS 14.2, *) {
            list.append(.systemAudio)
        }
        list.append(contentsOf: Self.enumerateInputDevices())
        list.append(.testSignal)
        return list
    }

    func start(source: AudioSource) {
        stop()
        currentSource = source

        switch source {
        case .systemAudio:
            if #available(macOS 14.2, *) {
                startSystemAudioTap()
            } else {
                onStatusChange?(.error("System Audio Tap membutuhkan macOS 14.2+. Pilih perangkat input lain."))
            }
        case .inputDevice(_, let name, let deviceID):
            requestMicPermissionAndStart(deviceID: deviceID, deviceName: name)
        case .testSignal:
            startTestSignal()
        }
    }

    func stop() {
        testSignalTimer?.cancel()
        testSignalTimer = nil

        if activeDeviceID != kAudioObjectUnknown, let procID = ioProcID {
            AudioDeviceStop(activeDeviceID, procID)
            AudioDeviceDestroyIOProcID(activeDeviceID, procID)
        }
        ioProcID = nil
        activeDeviceID = kAudioObjectUnknown

        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }

        if #available(macOS 14.2, *) {
            if tapID != kAudioObjectUnknown {
                AudioHardwareDestroyProcessTap(tapID)
                tapID = kAudioObjectUnknown
            }
        }

        isRunning = false
    }

    // MARK: - Built-in Stereo Demo Signal (for instant calibration & preview)

    private func startTestSignal() {
        let sampleRate = 48000.0
        processorBox.reconfigure(sampleRate: sampleRate, channelCount: 2)
        activeSampleRate = sampleRate
        activeChannels = 2
        testSampleIndex = 0
        testKickPhase = 0.0

        let framesPerTick = 800 // 60 Hz ticks * 800 samples = 48,000 samples/sec
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now(), repeating: .microseconds(16_667), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let twoPiOverSR = (2.0 * .pi) / sampleRate
            var i = 0
            while i < framesPerTick {
                let tBlock = Double(self.testSampleIndex) / sampleRate
                let beatPhase = tBlock.truncatingRemainder(dividingBy: 0.5)
                let beatNumber = Int(tBlock / 0.5) % 8
                let kickEnv = Float(exp(-beatPhase * 12.0) * (beatNumber % 2 == 0 ? 0.55 : 0.30))
                let kickFreq = 52.0 + 90.0 * exp(-beatPhase * 28.0)
                let kickPhaseInc = twoPiOverSR * kickFreq
                let padEnv = Float(0.22 + 0.14 * sin(2.0 * .pi * 0.25 * tBlock))
                let transEnv = (beatNumber == 2 || beatNumber == 6) ? Float(exp(-beatPhase * 30.0) * 0.25) : 0.0

                let blockEnd = min(framesPerTick, i + 32)
                while i < blockEnd {
                    let sIdx = Double(self.testSampleIndex)
                    self.testSampleIndex &+= 1
                    self.testKickPhase += kickPhaseInc
                    if self.testKickPhase > 2.0 * .pi { self.testKickPhase -= 2.0 * .pi }
                    let kick = Float(sin(self.testKickPhase)) * kickEnv
                    let toneL = Float(sin(sIdx * twoPiOverSR * 220.0) * 0.65 + sin(sIdx * twoPiOverSR * 330.0) * 0.35) * padEnv
                    let toneR = Float(sin(sIdx * twoPiOverSR * 220.6 + 0.35) * 0.65 + sin(sIdx * twoPiOverSR * 329.2 + 0.2) * 0.35) * padEnv
                    let trans = transEnv > 0.001 ? Float(sin(sIdx * twoPiOverSR * 1480.0)) * transEnv : 0.0

                    self.testBufL[i] = max(-0.98, min(0.98, kick + toneL + trans))
                    self.testBufR[i] = max(-0.98, min(0.98, kick + toneR - trans * 0.6))
                    i += 1
                }
            }
            self.testBufL.withUnsafeBufferPointer { ptrL in
                self.testBufR.withUnsafeBufferPointer { ptrR in
                    guard let baseL = ptrL.baseAddress, let baseR = ptrR.baseAddress else { return }
                    self.processorBox.processStereoBuffers(left: baseL, right: baseR, frameCount: framesPerTick)
                }
            }
        }
        testSignalTimer = timer
        timer.resume()
        isRunning = true
        onStatusChange?(.running(sampleRate: sampleRate, channels: 2))
    }

    // MARK: - System Audio Capture (CoreAudio Process Tap, macOS 14.2+)

    @available(macOS 14.2, *)
    private func startSystemAudioTap() {
        // Match LUFSBar: on multi-channel output interfaces (e.g. Audient iD14 with 6 output channels),
        // `stereoGlobalTapButExcludeProcesses` applies CoreAudio's multi-channel downmix attenuation (~-6 dB).
        // Tapping the output device's native stream directly (`excludingProcesses:deviceUID:stream:`)
        // preserves exact 0.0 dB unity gain on every output channel!
        let outputDeviceID = Self.defaultOutputDeviceID()
        let outputUID = outputDeviceID.flatMap { Self.deviceUID($0) }
        let outputStreamChannels = outputDeviceID.flatMap { Self.deviceOutputStream0ChannelCount($0) } ?? 2

        let tapDescription: CATapDescription
        if let uid = outputUID, outputStreamChannels > 2 {
            tapDescription = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
        } else {
            tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        tapDescription.uuid = UUID()
        tapDescription.name = "WaveMeter System Audio Tap"
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var createdTapID: AudioObjectID = kAudioObjectUnknown
        var tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)

        // Graceful fallback to global stereo tap if device-stream tap fails on a virtual/unusual device
        if (tapStatus != noErr || createdTapID == kAudioObjectUnknown), outputStreamChannels > 2 {
            let fallbackTap = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            fallbackTap.uuid = tapDescription.uuid
            fallbackTap.name = "WaveMeter System Audio Tap"
            fallbackTap.muteBehavior = .unmuted
            fallbackTap.isPrivate = true
            tapStatus = AudioHardwareCreateProcessTap(fallbackTap, &createdTapID)
        }

        guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
            if tapStatus == -66748 || tapStatus == kAudioHardwareNotReadyError || tapStatus == kAudioHardwareIllegalOperationError {
                onStatusChange?(.permissionDenied("Izinkan \"System Audio Recording\" untuk WaveMeter di System Settings → Privacy & Security."))
            } else {
                onStatusChange?(.error("Gagal membuat System Audio Tap (OSStatus \(tapStatus)). Pastikan izin System Audio aktif."))
            }
            return
        }
        self.tapID = createdTapID

        var streamFormat = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(createdTapID, &formatAddress, 0, nil, &formatSize, &streamFormat)
        let tapSampleRate = (fmtStatus == noErr && streamFormat.mSampleRate > 0) ? streamFormat.mSampleRate : 48000.0
        let tapChannels = (fmtStatus == noErr && streamFormat.mChannelsPerFrame > 0) ? Int(streamFormat.mChannelsPerFrame) : max(2, outputStreamChannels)

        let aggregateUID = "com.local.wavemeter.aggregate.\(UUID().uuidString)"
        // Disable ASRC drift compensation on the single-clock tap-only aggregate device
        // so samples remain bit-exact without artificial resampling overshoot/ISP ringing.
        let tapOnlyDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "WaveMeter System Tap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: false,
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString
                ]
            ]
        ]

        var createdAggID: AudioObjectID = kAudioObjectUnknown
        var aggStatus = AudioHardwareCreateAggregateDevice(tapOnlyDesc as CFDictionary, &createdAggID)
        var resolvedTapBufferIndex: Int? = nil

        if aggStatus != noErr || createdAggID == kAudioObjectUnknown {
            var fallbackDesc = tapOnlyDesc
            fallbackDesc[kAudioAggregateDeviceTapListKey] = [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDescription.uuid.uuidString
                ]
            ]
            if let uid = outputUID {
                fallbackDesc[kAudioAggregateDeviceMainSubDeviceKey] = uid
                fallbackDesc[kAudioAggregateDeviceSubDeviceListKey] = [
                    [kAudioSubDeviceUIDKey: uid]
                ]
            }
            aggStatus = AudioHardwareCreateAggregateDevice(fallbackDesc as CFDictionary, &createdAggID)
            if aggStatus == noErr && createdAggID != kAudioObjectUnknown {
                let totalInputBuffers = Self.deviceInputBufferCount(createdAggID) ?? 1
                if totalInputBuffers > 1 {
                    resolvedTapBufferIndex = totalInputBuffers - 1
                }
            }
        }

        guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
            stop()
            onStatusChange?(.error("Gagal membuat Aggregate Audio Device (OSStatus \(aggStatus))."))
            return
        }
        self.aggregateDeviceID = createdAggID

        let actualRate = Self.deviceNominalSampleRate(createdAggID) ?? tapSampleRate
        let actualChannels = (resolvedTapBufferIndex != nil) ? tapChannels : (Self.deviceInputChannelCount(createdAggID) ?? tapChannels)

        startIOProc(
            on: createdAggID,
            sampleRate: actualRate,
            channels: max(1, min(8, actualChannels)),
            tapBufferIndex: resolvedTapBufferIndex
        )
    }

    // MARK: - Hardware / Virtual Input Device Capture

    private func requestMicPermissionAndStart(deviceID: AudioDeviceID, deviceName: String) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            startInputDevice(deviceID: deviceID, deviceName: deviceName)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.startInputDevice(deviceID: deviceID, deviceName: deviceName)
                    } else {
                        self.onStatusChange?(.permissionDenied("Izin Mikrofon ditolak untuk \(deviceName). Aktifkan di System Settings."))
                    }
                }
            }
        case .denied, .restricted:
            onStatusChange?(.permissionDenied("Izin Mikrofon diperlukan untuk \(deviceName). Buka System Settings → Privacy & Security → Microphone."))
        @unknown default:
            startInputDevice(deviceID: deviceID, deviceName: deviceName)
        }
    }

    private func startInputDevice(deviceID: AudioDeviceID, deviceName: String) {
        let sampleRate = Self.deviceNominalSampleRate(deviceID) ?? 48000.0
        let channels = Self.deviceInputChannelCount(deviceID) ?? 2
        guard channels > 0 else {
            onStatusChange?(.error("Perangkat \(deviceName) tidak memiliki channel input."))
            return
        }
        startIOProc(on: deviceID, sampleRate: sampleRate, channels: min(8, channels))
    }

    // MARK: - Shared CoreAudio IOProc

    private func startIOProc(on deviceID: AudioObjectID, sampleRate: Double, channels: Int, tapBufferIndex: Int? = nil) {
        processorBox.reconfigure(sampleRate: sampleRate, channelCount: channels, tapBufferIndex: tapBufferIndex)
        activeSampleRate = sampleRate
        activeChannels = channels

        let box = processorBox
        var newProcID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&newProcID, deviceID, ioQueue) { _, inInputData, _, _, _ in
            box.processBufferList(inInputData)
        }

        guard createStatus == noErr, let procID = newProcID else {
            stop()
            onStatusChange?(.error("Gagal mendaftarkan Audio IOProc (OSStatus \(createStatus))."))
            return
        }

        let startStatus = AudioDeviceStart(deviceID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, procID)
            stop()
            if currentSource.isSystemAudio {
                onStatusChange?(.permissionDenied("Gagal memulai tangkapan System Audio (OSStatus \(startStatus)). Izinkan di System Settings → Privacy & Security → Screen & System Audio Recording."))
            } else {
                onStatusChange?(.error("Gagal memulai perangkat audio (OSStatus \(startStatus))."))
            }
            return
        }

        self.activeDeviceID = deviceID
        self.ioProcID = procID
        self.isRunning = true
        onStatusChange?(.running(sampleRate: sampleRate, channels: channels))
    }

    // MARK: - Hardware Change Listeners

    private func installHardwareListeners() {
        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let outBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard let self, self.isRunning, self.currentSource.isSystemAudio else { return }
                self.start(source: .systemAudio)
            }
        }
        defaultOutputListenerBlock = outBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            DispatchQueue.main,
            outBlock
        )

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.onDevicesChanged?(self.availableSources())
        }
        devicesListenerBlock = devBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            DispatchQueue.main,
            devBlock
        )
    }

    private func removeHardwareListeners() {
        if let outBlock = defaultOutputListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                outBlock
            )
        }
        if let devBlock = devicesListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                devBlock
            )
        }
    }

    // MARK: - CoreAudio Query Helpers

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func defaultOutputDeviceUID() -> String? {
        guard let deviceID = defaultOutputDeviceID() else { return nil }
        return deviceUID(deviceID)
    }

    private static func deviceOutputStream0ChannelCount(_ deviceID: AudioDeviceID) -> Int? {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr,
              streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) else {
            return nil
        }
        let count = Int(streamsSize) / MemoryLayout<AudioStreamID>.size
        var streams = [AudioStreamID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(deviceID, &streamsAddr, 0, nil, &streamsSize, &streams) == noErr,
              let firstStream = streams.first, firstStream != kAudioObjectUnknown else {
            return nil
        }
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyVirtualFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(firstStream, &fmtAddr, 0, nil, &formatSize, &format) == noErr,
              format.mChannelsPerFrame > 0 else {
            return nil
        }
        return Int(format.mChannelsPerFrame)
    }

    private static func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let unwrapped = cfStr?.takeRetainedValue() else { return nil }
        return unwrapped as String
    }

    private static func deviceName(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let unwrapped = cfStr?.takeRetainedValue() else { return nil }
        return unwrapped as String
    }

    private static func deviceNominalSampleRate(_ deviceID: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        guard status == noErr, rate > 0 else { return nil }
        return rate
    }

    private static func deviceInputChannelCount(_ deviceID: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return nil
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        let bufferListPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, bufferListPtr) == noErr else {
            return nil
        }

        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPtr)
        let total = buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
        return total > 0 ? total : nil
    }

    private static func deviceInputBufferCount(_ deviceID: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return nil
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        let bufferListPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, bufferListPtr) == noErr else {
            return nil
        }

        return UnsafeMutableAudioBufferListPointer(bufferListPtr).count
    }

    private static func enumerateInputDevices() -> [AudioSource] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceIDs) == noErr else {
            return []
        }

        var sources: [AudioSource] = []
        for id in deviceIDs {
            guard let channels = deviceInputChannelCount(id), channels > 0,
                  let uid = deviceUID(id),
                  let name = deviceName(id) else { continue }
            if uid.hasPrefix("com.local.wavemeter.") { continue }
            sources.append(.inputDevice(uid: uid, name: name, deviceID: id))
        }
        return sources
    }
}
