import AppKit
import QuartzCore
import SwiftUI
import WaveMeterCore

struct StereoLevelMeterView: View {
    let renderController: LiveRenderController
    @ObservedObject var telemetryFeed: TelemetryFeed
    let theme: MeterTheme
    let onResetPeaks: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            ClipHeaderRow(
                telemetryFeed: telemetryFeed,
                theme: theme,
                onResetPeaks: onResetPeaks
            )

            // Vertical L | Static dB Ruler | R meters (100% GPU CALayers, zero CPU draw(_:)!)
            ZStack {
                StereoBarsNSViewRepresentable(renderController: renderController, theme: theme)
                StaticDBScaleRuler(clipColor: theme.clipColor)
                    .allowsHitTesting(false)
            }

            MeterFooterTelemetry(telemetryFeed: telemetryFeed, theme: theme)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(StudioPalette.panelBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(StudioPalette.border, lineWidth: 1)
                )
        )
    }
}

private struct ClipHeaderRow: View {
    @ObservedObject var telemetryFeed: TelemetryFeed
    let theme: MeterTheme
    let onResetPeaks: () -> Void

    var body: some View {
        Button(action: onResetPeaks) {
            HStack(spacing: 4) {
                clipLED(label: "L", active: telemetryFeed.state.leftClipped)
                clipLED(label: "R", active: telemetryFeed.state.rightClipped)
            }
        }
        .buttonStyle(.plain)
        .help("Klik untuk reset Peak Hold, Clip & Integrated LUFS")
    }

    private func clipLED(label: String, active: Bool) -> some View {
        Text(active ? "CLIP" : label)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(active ? Color.white : StudioPalette.textMuted)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(active ? theme.clipColor : StudioPalette.canvasBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(active ? theme.clipColor : StudioPalette.border, lineWidth: 1)
                    )
            )
    }
}

private struct StaticDBScaleRuler: View, Equatable {
    let clipColor: Color
    private let scaleMarks: [Double] = [0, -3, -6, -12, -18, -24, -36, -48, -60]

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let midX = geo.size.width * 0.5
            ZStack(alignment: .top) {
                ForEach(scaleMarks, id: \.self) { db in
                    let pos = AudioMeterMath.dbToMeterPosition(db)
                    let y = max(5, min(height - 5, height * (1.0 - pos)))
                    Text(db == 0 ? "0" : "\(Int(abs(db)))")
                        .font(.system(size: 8.5, weight: db == 0 || db == -6 || db == -12 ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(db == 0 ? clipColor : StudioPalette.textMuted)
                        .position(x: midX, y: y)
                }
            }
        }
    }
}

// MARK: - Zero-CPU Pure GPU CALayer Stereo Bars View

private struct StereoBarsNSViewRepresentable: NSViewRepresentable {
    let renderController: LiveRenderController
    let theme: MeterTheme

    func makeNSView(context: Context) -> StereoBarsNSView {
        let view = StereoBarsNSView(renderController: renderController)
        view.applyTheme(theme)
        renderController.meterBarsView = view
        return view
    }

    func updateNSView(_ nsView: StereoBarsNSView, context: Context) {
        renderController.meterBarsView = nsView
        nsView.applyTheme(theme)
    }
}

/// Hardware-composited CALayer stereo level meter: updates ONLY layer frames inside CATransaction
/// (zero CPU CGContext draw(_:) calls at 60 FPS!).
@MainActor
final class StereoBarsNSView: NSView {
    private unowned let renderController: LiveRenderController
    private var currentTheme: MeterTheme = .studioEmerald

    private let bgL = CALayer()
    private let bgR = CALayer()
    private let gradL = CAGradientLayer()
    private let gradR = CAGradientLayer()
    private let maskL = CALayer()
    private let maskR = CALayer()
    private let rmsL = CALayer()
    private let rmsR = CALayer()
    private let segLayer = CAShapeLayer()
    private let holdL = CALayer()
    private let holdR = CALayer()

    private var cachedLayoutSize: CGSize = .zero
    private var leftX: CGFloat = 0
    private var rightX: CGFloat = 0
    private var barW: CGFloat = 14
    private var barH: CGFloat = 100

    init(renderController: LiveRenderController) {
        self.renderController = renderController
        super.init(frame: .zero)
        wantsLayer = true
        setupLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    private func setupLayers() {
        let root = CALayer()
        root.isGeometryFlipped = true
        self.layer = root

        for bg in [bgL, bgR] {
            bg.backgroundColor = StudioPalette.cgCanvasBackground
            bg.cornerRadius = 4
            bg.borderWidth = 1
            bg.borderColor = StudioPalette.cgBorder
            bg.masksToBounds = true
            root.addSublayer(bg)
        }

        maskL.backgroundColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        maskR.backgroundColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

        gradL.startPoint = CGPoint(x: 0.5, y: 0.0)
        gradL.endPoint = CGPoint(x: 0.5, y: 1.0)
        gradL.mask = maskL
        bgL.addSublayer(gradL)

        gradR.startPoint = CGPoint(x: 0.5, y: 0.0)
        gradR.endPoint = CGPoint(x: 0.5, y: 1.0)
        gradR.mask = maskR
        bgR.addSublayer(gradR)

        let rmsColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.45)
        rmsL.backgroundColor = rmsColor
        rmsR.backgroundColor = rmsColor
        bgL.addSublayer(rmsL)
        bgR.addSublayer(rmsR)

        segLayer.fillColor = StudioPalette.cgCanvasDivider
        root.addSublayer(segLayer)

        holdL.isHidden = true
        holdR.isHidden = true
        bgL.addSublayer(holdL)
        bgR.addSublayer(holdR)

        applyTheme(currentTheme)
    }

    func applyTheme(_ theme: MeterTheme) {
        guard currentTheme != theme || gradL.colors == nil else { return }
        currentTheme = theme

        let posWarn = AudioMeterMath.dbToMeterPosition(-12.0)
        let posHot = AudioMeterMath.dbToMeterPosition(-3.0)
        let colors: [CGColor] = [
            theme.cgClip(alpha: 1.0),
            theme.cgClip(alpha: 1.0),
            theme.cgWarn(alpha: 1.0),
            theme.cgWarn(alpha: 1.0),
            theme.cgPrimary(alpha: 1.0),
            theme.cgPrimary(alpha: 0.65)
        ]
        let locations: [NSNumber] = [
            0.0,
            NSNumber(value: max(0.01, 1.0 - posHot)),
            NSNumber(value: max(0.02, 1.0 - posHot + 0.03)),
            NSNumber(value: max(0.03, 1.0 - posWarn)),
            NSNumber(value: max(0.04, 1.0 - posWarn + 0.04)),
            1.0
        ]

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradL.colors = colors
        gradL.locations = locations
        gradR.colors = colors
        gradR.locations = locations
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size.width > 30, size.height > 8, size != cachedLayoutSize else { return }
        cachedLayoutSize = size

        let rulerW: CGFloat = 26
        let gap: CGFloat = 4
        barW = max(12, (size.width - rulerW - gap * 2) * 0.5)
        barH = size.height
        leftX = 0
        rightX = barW + gap + rulerW + gap

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        bgL.frame = CGRect(x: leftX, y: 0, width: barW, height: barH)
        bgR.frame = CGRect(x: rightX, y: 0, width: barW, height: barH)
        gradL.frame = CGRect(x: 1, y: 0, width: barW - 2, height: barH)
        gradR.frame = CGRect(x: 1, y: 0, width: barW - 2, height: barH)

        // Rebuild static LED divider path ONCE on resize
        let segPath = CGMutablePath()
        var y: CGFloat = 5.0
        while y < barH {
            segPath.addRect(CGRect(x: leftX, y: y, width: barW, height: 1.0))
            segPath.addRect(CGRect(x: rightX, y: y, width: barW, height: 1.0))
            y += 5.0
        }
        segLayer.frame = bounds
        segLayer.path = segPath

        CATransaction.commit()
        updateMeters()
    }

    /// Updates GPU layer geometry directly from LiveRenderController (~4 microseconds, 0% bitmap CPU!).
    func updateMeters() {
        guard barH > 8, barW > 4 else { return }

        let leftState = renderController.leftState
        let rightState = renderController.rightState

        let peakHL = barH * CGFloat(AudioMeterMath.dbToMeterPosition(leftState.peakDB))
        let peakHR = barH * CGFloat(AudioMeterMath.dbToMeterPosition(rightState.peakDB))
        let rmsHL = barH * CGFloat(AudioMeterMath.dbToMeterPosition(leftState.rmsDB))
        let rmsHR = barH * CGFloat(AudioMeterMath.dbToMeterPosition(rightState.rmsDB))

        let inset = max(2.5, barW * 0.22)
        let rmsW = max(2, barW - inset * 2)
        let gradW = max(2, barW - 2)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        maskL.frame = CGRect(x: 0, y: barH - peakHL, width: gradW, height: peakHL)
        maskR.frame = CGRect(x: 0, y: barH - peakHR, width: gradW, height: peakHR)
        rmsL.frame = CGRect(x: inset, y: barH - rmsHL, width: rmsW, height: rmsHL)
        rmsR.frame = CGRect(x: inset, y: barH - rmsHR, width: rmsW, height: rmsHR)

        updateHoldLayer(holdL, db: leftState.peakHoldDB, width: gradW)
        updateHoldLayer(holdR, db: rightState.peakHoldDB, width: gradW)

        CATransaction.commit()
    }

    private func updateHoldLayer(_ layer: CALayer, db: Double, width: CGFloat) {
        let pos = AudioMeterMath.dbToMeterPosition(db)
        if pos <= 0.005 {
            layer.isHidden = true
            return
        }
        layer.isHidden = false
        let holdY = max(1, min(barH - 3, barH * (1.0 - CGFloat(pos))))
        layer.frame = CGRect(x: 1, y: holdY, width: width, height: 2.2)
        layer.backgroundColor = db >= -1.0
            ? currentTheme.cgClip(alpha: 1.0)
            : (db >= -9.0 ? currentTheme.cgWarn(alpha: 1.0) : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    }
}

private struct MeterFooterTelemetry: View {
    @ObservedObject var telemetryFeed: TelemetryFeed
    let theme: MeterTheme

    var body: some View {
        let s = telemetryFeed.state
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                VStack(spacing: 1) {
                    Text("L")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.primaryColor)
                    Text(s.leftPeakText)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(StudioPalette.textSecondary)
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 1) {
                    Text("R")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.secondaryColor)
                    Text(s.rightPeakText)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(StudioPalette.textSecondary)
                }
                .frame(maxWidth: .infinity)
            }

            Divider().overlay(StudioPalette.border)

            VStack(spacing: 4) {
                HStack {
                    Text("PHASE")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(StudioPalette.textMuted)
                    Spacer()
                    Text(s.correlationText)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(correlationColor(s))
                }

                GeometryReader { geo in
                    let w = geo.size.width
                    let h = geo.size.height
                    let mid = w * 0.5
                    let norm = CGFloat((s.correlation + 1.0) * 0.5)
                    let posX = max(2, min(w - 2, norm * w))
                    let color = correlationColor(s)

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(StudioPalette.canvasBackground)
                            .overlay(Capsule().stroke(StudioPalette.border, lineWidth: 1))

                        let fillX = min(mid, posX)
                        let fillW = abs(posX - mid)
                        Rectangle()
                            .fill(color.opacity(0.65))
                            .frame(width: max(2, fillW), height: h - 2)
                            .offset(x: fillX)
                            .clipShape(Capsule())

                        Rectangle()
                            .fill(Color.white.opacity(0.35))
                            .frame(width: 1, height: h)
                            .offset(x: mid)

                        Circle()
                            .fill(color)
                            .frame(width: 6, height: 6)
                            .offset(x: posX - 3)
                    }
                }
                .frame(height: 8)

                HStack {
                    Text("-1")
                    Spacer()
                    Text("0")
                    Spacer()
                    Text("+1")
                }
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .foregroundStyle(StudioPalette.textMuted)
            }
        }
    }

    private func correlationColor(_ s: TelemetryState) -> Color {
        if s.isSilent { return StudioPalette.textMuted }
        if s.correlation < -0.15 { return theme.clipColor }
        if s.correlation < 0.25 { return theme.warnColor }
        return theme.primaryColor
    }
}
