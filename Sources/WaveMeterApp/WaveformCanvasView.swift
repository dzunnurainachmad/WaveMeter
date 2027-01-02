import AppKit
import SwiftUI
import WaveMeterCore

struct WaveformCanvasView: View {
    let renderController: LiveRenderController
    let displayMode: WaveformDisplayMode
    let timeWindow: WaveformTimeWindow
    let gainScale: WaveformGainScale
    let theme: MeterTheme
    let isFrozen: Bool
    let status: CaptureStatus
    let onOpenSettings: () -> Void
    let onSwitchToDemo: () -> Void
    let onRetry: () -> Void

    var body: some View {
        ZStack {
            // Layer 1: Opaque Metal GPU CAMetalLayer (draws background + gridlines + waveform on GPU)
            MetalWaveformRepresentable(
                renderController: renderController,
                displayMode: displayMode,
                gainScale: gainScale,
                theme: theme
            )
            .padding(1)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(StudioPalette.border, lineWidth: 1)
            )

            // Layer 2: Lightweight static text labels only (never re-rendered on audio frames)
            WaveformStaticLabelsView(
                displayMode: displayMode,
                timeWindow: timeWindow,
                gainScale: gainScale,
                theme: theme
            )
            .allowsHitTesting(false)

            // Layer 3: Static mode & frozen badges
            VStack {
                HStack {
                    modeBadge
                    Spacer()
                    if isFrozen {
                        HStack(spacing: 5) {
                            Image(systemName: "pause.fill")
                                .font(.system(size: 9, weight: .bold))
                            Text("FROZEN")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                        }
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(theme.warnColor, in: Capsule())
                    }
                }
                .padding(10)
                Spacer()
            }

            if case .permissionDenied(let message) = status {
                statusOverlay(
                    icon: "lock.shield.fill",
                    title: "Izin Audio Diperlukan",
                    message: message,
                    showSettings: true
                )
            } else if case .error(let message) = status {
                statusOverlay(
                    icon: "exclamationmark.triangle.fill",
                    title: "Gagal Menangkap Audio",
                    message: message,
                    showSettings: false
                )
            }
        }
    }

    private var modeBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(status.isRunning ? (isFrozen ? theme.warnColor : theme.primaryColor) : theme.clipColor)
                .frame(width: 6, height: 6)
            Text(displayMode.rawValue.uppercased())
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(StudioPalette.textSecondary)
            if displayMode != .oscilloscope {
                Text("• \(timeWindow.label)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioPalette.textMuted)
            }
            if gainScale != .x1 {
                Text("• \(gainScale.label)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.primaryColor)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(StudioPalette.panelBackground.opacity(0.82), in: Capsule())
        .overlay(Capsule().stroke(StudioPalette.border, lineWidth: 1))
    }

    private func statusOverlay(icon: String, title: String, message: String, showSettings: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 26))
                .foregroundStyle(theme.warnColor)
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(StudioPalette.textPrimary)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(StudioPalette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            HStack(spacing: 10) {
                if showSettings {
                    Button("Buka System Settings") { onOpenSettings() }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.primaryColor)
                }
                Button("Coba Lagi") { onRetry() }
                    .buttonStyle(.bordered)
                Button("Gunakan Demo Signal") { onSwitchToDemo() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(20)
        .background(StudioPalette.panelBackground.opacity(0.95), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(StudioPalette.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 20)
    }
}

// MARK: - Static Text Labels Overlay (Zero Per-Frame Cost)

private struct WaveformStaticLabelsView: View, Equatable {
    let displayMode: WaveformDisplayMode
    let timeWindow: WaveformTimeWindow
    let gainScale: WaveformGainScale
    let theme: MeterTheme

    var body: some View {
        Canvas { context, size in
            guard size.width > 10, size.height > 10 else { return }
            let w = size.width
            let h = size.height
            let g = gainScale.rawValue
            let zeroColor = theme.clipColor.opacity(0.88)

            // Maps Metal NDC Y (+1 = top, -1 = bottom) to SwiftUI Y (0 = top, h = bottom)
            func ndcToY(_ ndcY: Double) -> CGFloat {
                h * CGFloat((1.0 - ndcY) * 0.5)
            }

            switch displayMode {
            case .mirrored:
                let maxAmp = 0.88
                if g <= 1.01 {
                    drawLabel(in: &context, text: "0 dB", at: CGPoint(x: w - 34, y: ndcToY(maxAmp) - 13), color: zeroColor)
                }
                if 0.501 * g <= 1.02 {
                    let y = ndcToY(min(1.0, 0.501 * g) * maxAmp)
                    drawLabel(in: &context, text: "-6 dB", at: CGPoint(x: w - 38, y: y - 12), color: StudioPalette.textMuted)
                }
                if 0.251 * g <= 1.02 {
                    let y = ndcToY(min(1.0, 0.251 * g) * maxAmp)
                    drawLabel(in: &context, text: "-12 dB", at: CGPoint(x: w - 42, y: y - 12), color: StudioPalette.textMuted)
                }
                drawTimeLabels(in: &context, size: size)

            case .stereoSplit:
                let maxAmp = 0.42
                drawLabel(in: &context, text: "L", at: CGPoint(x: 12, y: 36), color: theme.primaryColor)
                drawLabel(in: &context, text: "R", at: CGPoint(x: 12, y: h * 0.5 + 10), color: theme.secondaryColor)

                if g <= 1.01 {
                    // 0 dB headroom ceiling labels for both Left and Right channels
                    drawLabel(in: &context, text: "0 dB", at: CGPoint(x: w - 34, y: max(2, ndcToY(0.5 + maxAmp) - 12)), color: zeroColor)
                    drawLabel(in: &context, text: "0 dB", at: CGPoint(x: w - 34, y: ndcToY(-0.5 + maxAmp) - 12), color: zeroColor)
                }
                if 0.501 * g <= 1.02 {
                    let dy = min(1.0, 0.501 * g) * maxAmp
                    drawLabel(in: &context, text: "-6 dB", at: CGPoint(x: w - 38, y: ndcToY(0.5 + dy) - 12), color: StudioPalette.textMuted)
                    drawLabel(in: &context, text: "-6 dB", at: CGPoint(x: w - 38, y: ndcToY(-0.5 + dy) - 12), color: StudioPalette.textMuted)
                }
                drawTimeLabels(in: &context, size: size)

            case .oscilloscope:
                if g <= 1.01 {
                    drawLabel(in: &context, text: "0 dB", at: CGPoint(x: w - 34, y: ndcToY(0.86) - 13), color: zeroColor)
                }
                drawLabel(in: &context, text: "TRIG ↗ 0.0", at: CGPoint(x: w - 74, y: h - 18), color: StudioPalette.textMuted)
            }
        }
    }

    private func drawTimeLabels(in context: inout GraphicsContext, size: CGSize) {
        let w = size.width
        let h = size.height
        let total = timeWindow.rawValue
        let labels: [(CGFloat, String)] = [
            (8, String(format: "-%.0fs", total)),
            (w * 0.25 + 4, String(format: "-%.1fs", total * 0.75)),
            (w * 0.50 + 4, String(format: "-%.1fs", total * 0.50)),
            (w * 0.75 + 4, String(format: "-%.1fs", total * 0.25)),
            (w - 34, "NOW")
        ]
        for (x, text) in labels {
            drawLabel(
                in: &context,
                text: text,
                at: CGPoint(x: x, y: h - 16),
                color: text == "NOW" ? theme.primaryColor.opacity(0.85) : StudioPalette.textMuted
            )
        }
    }

    private func drawLabel(in context: inout GraphicsContext, text: String, at point: CGPoint, color: Color) {
        let resolved = context.resolve(
            Text(text)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
        )
        context.draw(resolved, at: point, anchor: .topLeading)
    }
}

// MARK: - Metal GPU Waveform Representable

private struct MetalWaveformRepresentable: NSViewRepresentable {
    let renderController: LiveRenderController
    let displayMode: WaveformDisplayMode
    let gainScale: WaveformGainScale
    let theme: MeterTheme

    func makeNSView(context: Context) -> MetalWaveformNSView {
        let view = MetalWaveformNSView(renderController: renderController)
        view.displayMode = displayMode
        view.gainScale = gainScale
        view.theme = theme
        renderController.waveformView = view
        return view
    }

    func updateNSView(_ nsView: MetalWaveformNSView, context: Context) {
        renderController.waveformView = nsView
        if nsView.displayMode != displayMode || nsView.gainScale != gainScale || nsView.theme != theme {
            nsView.displayMode = displayMode
            nsView.gainScale = gainScale
            nsView.theme = theme
            nsView.renderNow()
        }
    }
}
