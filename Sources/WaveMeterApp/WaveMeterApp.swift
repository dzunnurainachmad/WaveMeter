import AppKit
import SwiftUI
import WaveMeterCore

@main
enum WaveMeterEntry {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var viewModel: WaveMeterViewModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let vm = WaveMeterViewModel()
        self.viewModel = vm

        let contentView = ContentView(viewModel: vm)
        let hostingView = NSHostingView(rootView: contentView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "WaveMeter"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .visible
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(red: 0.065, green: 0.072, blue: 0.088, alpha: 1.0)
        window.appearance = NSAppearance(named: .darkAqua)
        window.minSize = NSSize(width: 720, height: 360)
        window.contentView = hostingView
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("WaveMeterMainWindow")

        vm.onAlwaysOnTopChanged = { [weak window] floating in
            window?.level = floating ? .floating : .normal
        }

        self.window = window
        setupMenus()

        window.makeKeyAndOrderFront(nil)
        vm.attachDisplayLink(to: window)
        NSApp.activate(ignoringOtherApps: true)

        // Optional headless-friendly demo screenshot mode: WaveMeter --capture-demo <output.png>
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--capture-demo"), idx + 1 < args.count {
            let outputPath = args[idx + 1]
            vm.selectSource(.testSignal)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.2) { [weak self] in
                self?.captureWindowScreenshot(to: outputPath)
                NSApp.terminate(nil)
            }
        }
    }

    private func captureWindowScreenshot(to path: String) {
        guard let window,
              let vm = viewModel,
              let targetView = window.contentView?.superview ?? window.contentView else {
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        let bounds = targetView.bounds
        let scale = window.backingScaleFactor
        let pixelW = Int((bounds.width * scale).rounded())
        let pixelH = Int((bounds.height * scale).rounded())
        guard pixelW > 0, pixelH > 0 else { return }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return }
        rep.size = bounds.size

        // 1. Capture crisp macOS window chrome, toolbar, labels, badges, GPU CALayer stereo meters & telemetry
        targetView.cacheDisplay(in: bounds, to: rep)

        // 2. Composite real Metal GPU rendered waveform (grid + Chaikin waveform + RMS core) into its exact rect
        if let metalView = vm.renderController.waveformView,
           let metalCG = metalView.renderToCGImage(),
           let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            let metalRect = metalView.convert(metalView.bounds, to: targetView)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let cg = ctx.cgContext
            cg.saveGState()
            let clipPath = CGPath(roundedRect: metalRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
            cg.addPath(clipPath)
            cg.clip()
            // Lighten blend preserves crisp static labels & badges while compositing the exact Metal waveform
            cg.setBlendMode(.lighten)
            cg.draw(metalCG, in: metalRect)
            cg.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
            print("Captured Metal frame: \(metalCG.width)x\(metalCG.height)")
        } else {
            fputs("Warning: renderToCGImage returned nil\n", stderr)
        }

        if let png = rep.representation(using: .png, properties: [:]) {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? png.write(to: url)
        }
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard let window else { return }
        viewModel?.attachDisplayLink(to: window)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window else { return }
        let isVisible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        viewModel?.setWindowVisible(isVisible)
    }

    func windowWillMiniaturize(_ notification: Notification) {
        viewModel?.setWindowVisible(false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        viewModel?.setWindowVisible(true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    // MARK: - Native Menu Bar & Keyboard Shortcuts

    private func setupMenus() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About WaveMeter", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide WaveMeter", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit WaveMeter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Meter / Controls menu
        let meterMenuItem = NSMenuItem()
        let meterMenu = NSMenu(title: "Meter")

        let freezeItem = NSMenuItem(title: "Freeze / Resume Waveform", action: #selector(toggleFreeze), keyEquivalent: " ")
        freezeItem.keyEquivalentModifierMask = []
        freezeItem.target = self
        meterMenu.addItem(freezeItem)

        let resetItem = NSMenuItem(title: "Reset Peak Hold & Clip", action: #selector(resetPeaks), keyEquivalent: "r")
        resetItem.keyEquivalentModifierMask = []
        resetItem.target = self
        meterMenu.addItem(resetItem)

        let clearItem = NSMenuItem(title: "Clear Waveform History", action: #selector(clearWaveform), keyEquivalent: "k")
        clearItem.target = self
        meterMenu.addItem(clearItem)

        meterMenu.addItem(.separator())

        let mode1 = NSMenuItem(title: "Waveform Mode", action: #selector(selectMirroredMode), keyEquivalent: "1")
        mode1.target = self
        meterMenu.addItem(mode1)

        let mode2 = NSMenuItem(title: "Stereo L/R Mode", action: #selector(selectStereoMode), keyEquivalent: "2")
        mode2.target = self
        meterMenu.addItem(mode2)

        let mode3 = NSMenuItem(title: "Oscilloscope Mode", action: #selector(selectScopeMode), keyEquivalent: "3")
        mode3.target = self
        meterMenu.addItem(mode3)

        meterMenu.addItem(.separator())

        let floatItem = NSMenuItem(title: "Always on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "t")
        floatItem.target = self
        meterMenu.addItem(floatItem)

        meterMenuItem.submenu = meterMenu
        mainMenu.addItem(meterMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func toggleFreeze() { viewModel?.toggleFreeze() }
    @objc private func resetPeaks() { viewModel?.resetPeaksAndClips() }
    @objc private func clearWaveform() { viewModel?.clearWaveform() }
    @objc private func toggleAlwaysOnTop() { viewModel?.toggleAlwaysOnTop() }
    @objc private func selectMirroredMode() { viewModel?.displayMode = .mirrored }
    @objc private func selectStereoMode() { viewModel?.displayMode = .stereoSplit }
    @objc private func selectScopeMode() { viewModel?.displayMode = .oscilloscope }
}
