import SwiftUI
import WaveMeterCore

struct ContentView: View {
    @ObservedObject var viewModel: WaveMeterViewModel

    var body: some View {
        VStack(spacing: 10) {
            topToolbar

            // Main metering workspace: Waveform + Stereo Level Meter
            HStack(spacing: 10) {
                WaveformCanvasView(
                    renderController: viewModel.renderController,
                    displayMode: viewModel.displayMode,
                    timeWindow: viewModel.timeWindow,
                    gainScale: viewModel.gainScale,
                    theme: viewModel.theme,
                    isFrozen: viewModel.isFrozen,
                    status: viewModel.status,
                    onOpenSettings: { viewModel.openSystemAudioPrivacySettings() },
                    onSwitchToDemo: { viewModel.selectSource(.testSignal) },
                    onRetry: { viewModel.retryCurrentSource() }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                StereoLevelMeterView(
                    renderController: viewModel.renderController,
                    telemetryFeed: viewModel.telemetryFeed,
                    theme: viewModel.theme,
                    onResetPeaks: { viewModel.resetPeaksAndClips() }
                )
                .frame(width: 112)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomTelemetryBar
        }
        .padding(12)
        .background(StudioPalette.windowBackground)
        .preferredColorScheme(.dark)
    }

    // MARK: - Top Control Bar (Never re-diffed during audio playback)

    private var topToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: sourceIcon(viewModel.selectedSource))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(viewModel.theme.primaryColor)

                Picker("Source", selection: Binding(
                    get: { viewModel.selectedSource },
                    set: { viewModel.selectSource($0) }
                )) {
                    ForEach(viewModel.availableSources) { source in
                        Text(source.displayName).tag(source)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(minWidth: 165, maxWidth: 220)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(StudioPalette.panelBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(StudioPalette.border, lineWidth: 1))

            Picker("Mode", selection: $viewModel.displayMode) {
                ForEach(WaveformDisplayMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 280)

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                toolbarIconButton(
                    systemName: viewModel.isFrozen ? "play.fill" : "pause.fill",
                    label: viewModel.isFrozen ? "Resume" : "Freeze",
                    active: viewModel.isFrozen,
                    activeColor: viewModel.theme.warnColor,
                    action: { viewModel.toggleFreeze() }
                )
                .help("Freeze / Resume waveform (Space)")

                toolbarIconButton(
                    systemName: "arrow.counterclockwise",
                    label: "Reset",
                    active: false,
                    activeColor: viewModel.theme.primaryColor,
                    action: { viewModel.resetPeaksAndClips() }
                )
                .help("Reset Peak Hold, Clip & Integrated LUFS (R)")

                toolbarIconButton(
                    systemName: "trash",
                    label: nil,
                    active: false,
                    activeColor: viewModel.theme.primaryColor,
                    action: { viewModel.clearWaveform() }
                )
                .help("Bersihkan riwayat waveform")

                toolbarIconButton(
                    systemName: viewModel.isAlwaysOnTop ? "pin.fill" : "pin",
                    label: nil,
                    active: viewModel.isAlwaysOnTop,
                    activeColor: viewModel.theme.primaryColor,
                    action: { viewModel.toggleAlwaysOnTop() }
                )
                .help("Always on Top (⌘T)")
            }
        }
    }

    private func toolbarIconButton(
        systemName: String,
        label: String?,
        active: Bool,
        activeColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemName)
                    .font(.system(size: 11, weight: .semibold))
                if let label {
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(active ? Color.black : StudioPalette.textPrimary)
            .padding(.horizontal, label == nil ? 8 : 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(active ? activeColor : StudioPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(active ? activeColor : StudioPalette.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func sourceIcon(_ source: AudioSource) -> String {
        switch source {
        case .systemAudio: return "speaker.wave.2.fill"
        case .inputDevice: return "mic.fill"
        case .testSignal: return "waveform.path.ecg"
        }
    }

    // MARK: - Bottom Telemetry & Settings Strip

    private var bottomTelemetryBar: some View {
        VStack(spacing: 8) {
            // Row 1: Full-width digital telemetry (LUFS M/S/I + Peak/RMS/Hold/Crest)
            TelemetryReadoutStrip(
                telemetryFeed: viewModel.telemetryFeed,
                theme: viewModel.theme
            )

            // Row 2: Compact static display controls (never re-diffed during audio playback)
            HStack(spacing: 8) {
                if viewModel.displayMode != .oscilloscope {
                    compactChipGroup(
                        items: WaveformTimeWindow.allCases,
                        selected: viewModel.timeWindow,
                        label: { $0.label },
                        onSelect: { viewModel.timeWindow = $0 }
                    )
                }

                compactChipGroup(
                    items: WaveformGainScale.allCases,
                    selected: viewModel.gainScale,
                    label: { $0.label },
                    onSelect: { viewModel.gainScale = $0 }
                )

                Button {
                    viewModel.peakHoldMode = viewModel.peakHoldMode == .twoSeconds ? .infinite : .twoSeconds
                } label: {
                    Text(viewModel.peakHoldMode == .twoSeconds ? "Hold 2s" : "Hold ∞")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(viewModel.peakHoldMode == .infinite ? viewModel.theme.primaryColor : StudioPalette.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(StudioPalette.panelBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(StudioPalette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Toggle Peak Hold: 2 detik atau Infinite")

                if viewModel.activeChannels > 2 {
                    compactChipGroup(
                        items: viewModel.availableChannelRoutings,
                        selected: viewModel.channelRouting,
                        label: { $0.shortLabel },
                        onSelect: { viewModel.channelRouting = $0 }
                    )
                    .help("Routing pasangan channel output pada audio interface multi-channel (0 dB unity)")
                }

                Spacer(minLength: 4)

                HStack(spacing: 5) {
                    ForEach(MeterTheme.allCases) { palette in
                        Button {
                            viewModel.theme = palette
                        } label: {
                            Circle()
                                .fill(palette.primaryColor)
                                .frame(width: 11, height: 11)
                                .overlay(
                                    Circle()
                                        .stroke(Color.white, lineWidth: viewModel.theme == palette ? 1.5 : 0)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Tema \(palette.rawValue)")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(StudioPalette.panelBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(StudioPalette.border, lineWidth: 1))

                FooterFormatBadge(
                    status: viewModel.status,
                    telemetryFeed: viewModel.telemetryFeed
                )
            }
        }
    }

    private func compactChipGroup<T: Hashable>(
        items: [T],
        selected: T,
        label: @escaping (T) -> String,
        onSelect: @escaping (T) -> Void
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                let isSelected = item == selected
                Button {
                    onSelect(item)
                } label: {
                    Text(label(item))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isSelected ? Color.black : StudioPalette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(isSelected ? viewModel.theme.primaryColor : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(StudioPalette.panelBackground, in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6.5, style: .continuous).stroke(StudioPalette.border, lineWidth: 1))
    }
}

/// Dedicated ~6 Hz batched digital readout strip (LUFS M/S/I + Peak/RMS/Hold/Crest).
private struct TelemetryReadoutStrip: View {
    @ObservedObject var telemetryFeed: TelemetryFeed
    let theme: MeterTheme

    var body: some View {
        let s = telemetryFeed.state
        HStack(spacing: 10) {
            // Loudness (ITU-R BS.1770-4 LUFS) card
            HStack(spacing: 14) {
                metricTile(
                    title: "LUFS M",
                    value: s.lufsMText,
                    unit: "400ms",
                    valueColor: lufsColor(s.momentaryLUFS)
                )
                metricDivider
                metricTile(
                    title: "LUFS S",
                    value: s.lufsSText,
                    unit: "3.0s",
                    valueColor: StudioPalette.textPrimary
                )
                metricDivider
                metricTile(
                    title: "LUFS I",
                    value: s.lufsIText,
                    unit: "INT",
                    valueColor: lufsColor(s.integratedLUFS)
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(StudioPalette.panelBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(StudioPalette.border, lineWidth: 1))

            // Dynamics & Peak (dBFS) card
            HStack(spacing: 14) {
                metricTile(
                    title: "PEAK",
                    value: s.peakText,
                    unit: "dBFS",
                    valueColor: theme.colorForDB(s.stereoPeakDB)
                )
                metricDivider
                metricTile(
                    title: "RMS",
                    value: s.rmsText,
                    unit: "dBFS",
                    valueColor: StudioPalette.textPrimary
                )
                metricDivider
                metricTile(
                    title: "HOLD",
                    value: s.holdText,
                    unit: "dB",
                    valueColor: (s.leftClipped || s.rightClipped)
                        ? theme.clipColor
                        : theme.primaryColor
                )
                metricDivider
                metricTile(
                    title: "CREST",
                    value: s.crestText,
                    unit: "dB",
                    valueColor: StudioPalette.textSecondary
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(StudioPalette.panelBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(StudioPalette.border, lineWidth: 1))
        }
    }

    private func lufsColor(_ lufs: Double) -> Color {
        if lufs <= -70.0 { return StudioPalette.textMuted }
        if lufs >= -7.0 { return theme.clipColor }
        if lufs >= -11.0 { return theme.warnColor }
        return theme.primaryColor
    }

    private var metricDivider: some View {
        Rectangle()
            .fill(StudioPalette.border)
            .frame(width: 1, height: 24)
    }

    private func metricTile(title: String, value: String, unit: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(StudioPalette.textMuted)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 14, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(valueColor)
                Text(unit)
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioPalette.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FooterFormatBadge: View {
    let status: CaptureStatus
    @ObservedObject var telemetryFeed: TelemetryFeed

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(StudioPalette.textMuted)
            .help("Sample rate, channel, dan adaptive waveform jitter buffer aktif")
    }

    private var label: String {
        if case .running(let sr, let ch) = status {
            return String(format: "%.1fkHz • %dch • %dms", sr / 1000.0, ch, telemetryFeed.state.jitterCushionMs)
        }
        return "IDLE"
    }
}
