import AppKit
import Foundation
import QuartzCore
import SwiftUI
import WaveMeterCore

/// Direct render controller owned by WaveMeterViewModel.
/// Drives native AppKit layer-backed NSViews at 60 FPS VSync with ZERO SwiftUI diffing and ZERO per-frame heap allocations.
@MainActor
final class LiveRenderController {
    var columns: [WaveformColumn] = []
    var scopeLeft: [Float] = []
    var scopeRight: [Float] = []
    var scrollFraction: Double = 0.0
    var leftState: ChannelMeterState = .silence
    var rightState: ChannelMeterState = .silence

    weak var waveformView: MetalWaveformNSView?
    weak var meterBarsView: StereoBarsNSView?

    init() {
        columns.reserveCapacity(400)
        scopeLeft.reserveCapacity(512)
        scopeRight.reserveCapacity(512)
    }

    func reset() {
        columns.removeAll(keepingCapacity: true)
        scopeLeft.removeAll(keepingCapacity: true)
        scopeRight.removeAll(keepingCapacity: true)
        scrollFraction = 0.0
        leftState = .silence
        rightState = .silence
        markNeedsDisplay()
    }

    func markNeedsDisplay() {
        waveformView?.renderNow()
        meterBarsView?.updateMeters()
    }
}

/// Immutable value snapshot for numeric readouts so TelemetryFeed fires at most ONE SwiftUI update per 6 Hz tick.
struct TelemetryState: Equatable {
    var peakText: String = "-∞"
    var rmsText: String = "-∞"
    var holdText: String = "-∞"
    var crestText: String = "0.0"
    var lufsMText: String = "-∞"
    var lufsSText: String = "-∞"
    var lufsIText: String = "-∞"
    var momentaryLUFS: Double = -96.0
    var integratedLUFS: Double = -96.0
    var leftPeakText: String = "-∞"
    var rightPeakText: String = "-∞"
    var correlationText: String = "+0.00"
    var stereoPeakDB: Double = -96.0
    var correlation: Double = 0.0
    var leftClipped: Bool = false
    var rightClipped: Bool = false
    var isSilent: Bool = true
    var jitterCushionMs: Int = Int((AdaptiveJitterEstimator.defaultCushionSeconds * 1000.0).rounded())
}

/// Low-frequency (~6 Hz) batched digital readout feed observed ONLY by text readouts and LED badges.
@MainActor
final class TelemetryFeed: ObservableObject {
    @Published var state = TelemetryState()

    func update(
        left: ChannelMeterState,
        right: ChannelMeterState,
        stereoPeakDB peakDB: Double,
        stereoRMSDB rmsDB: Double,
        stereoPeakHoldDB holdDB: Double,
        crestFactorDB: Double,
        momentaryLUFS mLUFS: Double,
        shortTermLUFS sLUFS: Double,
        integratedLUFS iLUFS: Double,
        correlation corr: Double,
        isSilent silent: Bool,
        jitterCushionSeconds: Double? = nil
    ) {
        var next = state
        next.peakText = AudioMeterMath.formatDB(peakDB)
        next.rmsText = AudioMeterMath.formatDB(rmsDB)
        next.holdText = AudioMeterMath.formatDB(holdDB)
        next.crestText = silent ? "0.0" : String(format: "%.1f", crestFactorDB)
        next.lufsMText = AudioMeterMath.formatLUFS(mLUFS)
        next.lufsSText = AudioMeterMath.formatLUFS(sLUFS)
        next.lufsIText = AudioMeterMath.formatLUFS(iLUFS)
        if abs(next.momentaryLUFS - mLUFS) > 0.25 { next.momentaryLUFS = mLUFS }
        if abs(next.integratedLUFS - iLUFS) > 0.25 { next.integratedLUFS = iLUFS }
        next.leftPeakText = AudioMeterMath.formatDB(left.peakDB)
        next.rightPeakText = AudioMeterMath.formatDB(right.peakDB)
        next.correlationText = String(format: "%+.2f", corr)
        if abs(next.stereoPeakDB - peakDB) > 0.25 { next.stereoPeakDB = peakDB }
        if abs(next.correlation - corr) > 0.015 { next.correlation = corr }
        next.leftClipped = left.clipped
        next.rightClipped = right.clipped
        next.isSilent = silent
        if let cushion = jitterCushionSeconds {
            let ms = Int((cushion * 1000.0).rounded())
            if abs(next.jitterCushionMs - ms) >= 2 {
                next.jitterCushionMs = ms
            }
        }
        if state != next {
            state = next
        }
    }

    func reset() {
        let fresh = TelemetryState()
        if state != fresh {
            state = fresh
        }
    }
}

/// Settings & control ViewModel driven by a VSync-locked CADisplayLink and smooth 80ms-cushioned C1 PLL.
@MainActor
final class WaveMeterViewModel: NSObject, ObservableObject {
    let renderController = LiveRenderController()
    let telemetryFeed = TelemetryFeed()

    @Published var availableSources: [AudioSource] = []
    @Published var selectedSource: AudioSource = .systemAudio
    @Published var status: CaptureStatus = .idle

    @Published var displayMode: WaveformDisplayMode = .mirrored {
        didSet { refreshImmediately() }
    }
    @Published var timeWindow: WaveformTimeWindow = .fiveSeconds {
        didSet { refreshImmediately() }
    }
    @Published var gainScale: WaveformGainScale = .x1
    @Published var peakHoldMode: PeakHoldMode = .twoSeconds {
        didSet { engine.setPeakHoldMode(peakHoldMode) }
    }
    @Published var channelRouting: StereoChannelRouting = .allPairsUnity {
        didSet { engine.setChannelRouting(channelRouting) }
    }
    @Published var theme: MeterTheme = .studioEmerald
    @Published var isFrozen: Bool = false {
        didSet { updateRenderScheduling() }
    }
    @Published var isAlwaysOnTop: Bool = false {
        didSet { onAlwaysOnTopChanged?(isAlwaysOnTop) }
    }

    var onAlwaysOnTopChanged: ((Bool) -> Void)?

    private let engine = AudioCaptureEngine()
    private var displayLink: CADisplayLink?
    private var fallbackTimer: DispatchSourceTimer?
    private var idlePollTimer: DispatchSourceTimer?

    private var isWindowVisible: Bool = true
    private var isIdleSilent: Bool = false
    private var tickCounter: Int = 0

    // Adaptive jitter buffer + C1 PLL smooth scroll head state:
    // automatically tightens to ~22-30ms on wired/internal audio and expands smoothly on bursty devices (e.g. AirPods).
    private var adaptiveCushionSeconds: Double = AdaptiveJitterEstimator.defaultCushionSeconds
    private var smoothDisplayHead: Double = 0.0
    private var hasSyncedDisplayHead: Bool = false
    private var lastFrameTimestamp: CFTimeInterval = 0.0
    private var lastObservedAudioHead: Double = 0.0
    private var audioStallFrames: Int = 0

    var activeChannels: Int {
        if case .running(_, let ch) = status { return ch }
        return 2
    }

    var availableChannelRoutings: [StereoChannelRouting] {
        StereoChannelRouting.options(forChannelCount: activeChannels)
    }

    override init() {
        super.init()
        availableSources = engine.availableSources()

        engine.onStatusChange = { [weak self] newStatus in
            DispatchQueue.main.async {
                guard let self else { return }
                self.status = newStatus
                if case .running(_, let ch) = newStatus {
                    let valid = StereoChannelRouting.options(forChannelCount: ch)
                    if !valid.contains(self.channelRouting) {
                        self.channelRouting = .allPairsUnity
                    }
                }
            }
        }

        engine.onDevicesChanged = { [weak self] newSources in
            DispatchQueue.main.async {
                guard let self else { return }
                self.availableSources = newSources
                if !newSources.contains(self.selectedSource), let first = newSources.first {
                    self.selectSource(first)
                }
            }
        }

        if let preferred = availableSources.first {
            selectedSource = preferred
        }

        engine.start(source: selectedSource)
        startFallbackTimerIfNeeded()
    }

    deinit {
        displayLink?.invalidate()
        fallbackTimer?.cancel()
        idlePollTimer?.cancel()
        engine.stop()
    }

    /// Attaches a native macOS VSync-locked CADisplayLink from the host window.
    func attachDisplayLink(to window: NSWindow) {
        displayLink?.invalidate()
        fallbackTimer?.cancel()
        fallbackTimer = nil

        let link = window.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        applyDisplayLinkFrameRate()
        updateRenderScheduling()
    }

    func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else { return }
        isWindowVisible = visible
        if visible {
            hasSyncedDisplayHead = false
            lastFrameTimestamp = 0
        }
        updateRenderScheduling()
        if visible && !isFrozen {
            refreshImmediately()
        }
    }

    func selectSource(_ source: AudioSource) {
        selectedSource = source
        isFrozen = false
        isIdleSilent = false
        hasSyncedDisplayHead = false
        lastFrameTimestamp = 0
        audioStallFrames = 0
        adaptiveCushionSeconds = AdaptiveJitterEstimator.defaultCushionSeconds
        engine.start(source: source)
        updateRenderScheduling()
    }

    func toggleFreeze() {
        isFrozen.toggle()
        if !isFrozen {
            hasSyncedDisplayHead = false
            lastFrameTimestamp = 0
        }
    }

    func resetPeaksAndClips() {
        engine.resetPeaksAndClips()
        refreshImmediately()
    }

    func clearWaveform() {
        engine.resetAll()
        hasSyncedDisplayHead = false
        renderController.reset()
        telemetryFeed.reset()
    }

    func toggleAlwaysOnTop() {
        isAlwaysOnTop.toggle()
    }

    func openSystemAudioPrivacySettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        ]
        for str in urls {
            if let url = URL(string: str), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    func retryCurrentSource() {
        hasSyncedDisplayHead = false
        engine.start(source: selectedSource)
    }

    // MARK: - VSync DisplayLink & Idle Power Management

    private func applyDisplayLinkFrameRate() {
        guard let link = displayLink else {
            startFallbackTimerIfNeeded()
            return
        }
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        lastFrameTimestamp = 0
    }

    private func updateRenderScheduling() {
        let shouldRenderActive = isWindowVisible && !isFrozen && !isIdleSilent
        displayLink?.isPaused = !shouldRenderActive

        if displayLink == nil {
            if shouldRenderActive {
                startFallbackTimerIfNeeded()
            } else {
                fallbackTimer?.cancel()
                fallbackTimer = nil
            }
        }

        // Low-power 5 Hz drain timer whenever active VSync rendering is paused (hidden, frozen, or silent-idle)
        // so the SPSC ring buffer never overflows and Integrated LUFS keeps accumulating accurately.
        let shouldBackgroundDrain = !shouldRenderActive
        if shouldBackgroundDrain {
            if idlePollTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(40))
                timer.setEventHandler { [weak self] in
                    self?.handleBackgroundDrain()
                }
                idlePollTimer = timer
                timer.resume()
            }
        } else {
            idlePollTimer?.cancel()
            idlePollTimer = nil
        }
    }

    private func startFallbackTimerIfNeeded() {
        guard displayLink == nil else { return }
        fallbackTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.stepFrame(now: CACurrentMediaTime())
        }
        fallbackTimer = timer
        timer.resume()
    }

    private func handleBackgroundDrain() {
        let (isFullySilent, _, _, _) = engine.drainAndPollState(windowSeconds: timeWindow.rawValue)
        if isWindowVisible && !isFrozen && isIdleSilent && !isFullySilent {
            isIdleSilent = false
            hasSyncedDisplayHead = false
            lastFrameTimestamp = 0
            updateRenderScheduling()
            refreshImmediately()
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let presentTime = link.targetTimestamp > 0 ? link.targetTimestamp : link.timestamp
        stepFrame(now: presentTime)
    }

    private func stepFrame(now: CFTimeInterval) {
        guard isWindowVisible, !isFrozen else { return }

        // Drain all CoreAudio frames from the SPSC ring buffer cleanly (zero dropped buffers)
        let (isFullySilent, rawHead, colsPerSec, recommendedCushion) = engine.drainAndPollState(windowSeconds: timeWindow.rawValue)

        if isFullySilent {
            if !isIdleSilent {
                isIdleSilent = true
                renderFrame(displayHead: nil, updateTelemetry: true)
                updateRenderScheduling()
            }
            return
        }

        let dt: Double
        if lastFrameTimestamp > 0 {
            dt = min(0.05, max(0.004, now - lastFrameTimestamp))
        } else {
            dt = 1.0 / 60.0
        }
        lastFrameTimestamp = now

        // Smoothly slew adaptive cushion toward measured hardware burst target (faster grow, slower shrink)
        let cushionDiff = recommendedCushion - adaptiveCushionSeconds
        let slewRate = cushionDiff > 0 ? 0.060 : 0.012 // seconds of cushion change per real second
        let maxDelta = slewRate * dt
        adaptiveCushionSeconds += max(-maxDelta, min(maxDelta, cushionDiff))

        if abs(rawHead - lastObservedAudioHead) < 1e-6 {
            audioStallFrames += 1
        } else {
            lastObservedAudioHead = rawHead
            audioStallFrames = 0
        }

        let cushionCols = adaptiveCushionSeconds * colsPerSec
        let targetHead = max(0.0, rawHead - cushionCols)

        if !hasSyncedDisplayHead || abs(targetHead - smoothDisplayHead) > colsPerSec * 0.40 {
            smoothDisplayHead = targetHead
            hasSyncedDisplayHead = true
        } else if audioStallFrames < 12 {
            let nominalAdvance = dt * colsPerSec
            let phaseError = targetHead - smoothDisplayHead
            // Smooth C1 proportional rate nudge clamped to ±6% of nominal speed (imperceptible to eye, zero jumps)
            let maxNudge = nominalAdvance * 0.06
            let nudge = max(-maxNudge, min(maxNudge, phaseError * dt * 1.5))
            smoothDisplayHead = min(rawHead, smoothDisplayHead + nominalAdvance + nudge)
        }

        tickCounter &+= 1
        // 6 Hz batched telemetry updates (standard broadcast digital readout cadence, ~15x less SwiftUI layout work)
        renderFrame(displayHead: smoothDisplayHead, updateTelemetry: tickCounter % 10 == 0)
    }

    private func refreshImmediately() {
        let (_, rawHead, colsPerSec, recommendedCushion) = engine.drainAndPollState(windowSeconds: timeWindow.rawValue)
        adaptiveCushionSeconds = recommendedCushion
        smoothDisplayHead = max(0.0, rawHead - adaptiveCushionSeconds * colsPerSec)
        hasSyncedDisplayHead = true
        renderFrame(displayHead: smoothDisplayHead, updateTelemetry: true)
    }

    private func renderFrame(displayHead: Double?, updateTelemetry: Bool) {
        let needsWaveform = displayMode != .oscilloscope
        let needsScope = displayMode == .oscilloscope

        let frame = engine.fillRenderFrame(
            columns: &renderController.columns,
            scopeLeft: &renderController.scopeLeft,
            scopeRight: &renderController.scopeRight,
            windowSeconds: timeWindow.rawValue,
            maxColumns: 360,
            includeWaveform: needsWaveform,
            includeScope: needsScope,
            includeLUFS: updateTelemetry,
            displayHeadColumns: displayHead
        )

        renderController.scrollFraction = frame.scrollFraction
        renderController.leftState = frame.left
        renderController.rightState = frame.right
        renderController.markNeedsDisplay()

        if updateTelemetry {
            telemetryFeed.update(
                left: frame.left,
                right: frame.right,
                stereoPeakDB: frame.stereoPeakDB,
                stereoRMSDB: frame.stereoRMSDB,
                stereoPeakHoldDB: frame.stereoPeakHoldDB,
                crestFactorDB: frame.crestFactorDB,
                momentaryLUFS: frame.momentaryLUFS,
                shortTermLUFS: frame.shortTermLUFS,
                integratedLUFS: frame.integratedLUFS,
                correlation: frame.correlation,
                isSilent: frame.isSilent,
                jitterCushionSeconds: adaptiveCushionSeconds
            )
        }
    }
}
