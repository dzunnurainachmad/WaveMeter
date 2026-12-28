#!/usr/bin/env swift
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output.icns>\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(
    at: outputICNS.deletingLastPathComponent(),
    withIntermediateDirectories: true
)

let icnsEntries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

func renderPNGData(pixelSize: Int) -> Data {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fputs("Failed to create bitmap for size \(pixelSize)\n", stderr)
        exit(1)
    }
    rep.size = NSSize(width: pixelSize, height: pixelSize)

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        fputs("Failed to create graphics context for size \(pixelSize)\n", stderr)
        exit(1)
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    let s = CGFloat(pixelSize)

    // macOS rounded squircle background
    let inset = s * 0.06
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = s * 0.22
    let bgPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()

    // Deep studio navy gradient
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgGrad = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            NSColor(red: 0.09, green: 0.11, blue: 0.15, alpha: 1.0).cgColor,
            NSColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0).cgColor
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    cg.drawLinearGradient(bgGrad, start: CGPoint(x: s * 0.5, y: s), end: CGPoint(x: s * 0.5, y: 0), options: [])

    // Subtle oscilloscope gridlines
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.06).cgColor)
    cg.setLineWidth(max(1.0, s * 0.004))
    for i in 1..<5 {
        let p = inset + (s - inset * 2) * CGFloat(i) / 5.0
        cg.move(to: CGPoint(x: inset, y: p))
        cg.addLine(to: CGPoint(x: s - inset, y: p))
        cg.move(to: CGPoint(x: p, y: inset))
        cg.addLine(to: CGPoint(x: p, y: s - inset))
    }
    cg.strokePath()

    // Center axis
    let midY = s * 0.5
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
    cg.setLineWidth(max(1.0, s * 0.006))
    cg.move(to: CGPoint(x: inset, y: midY))
    cg.addLine(to: CGPoint(x: s - inset, y: midY))
    cg.strokePath()

    // Symmetric studio waveform bars (emerald -> amber -> coral peak)
    let heights: [CGFloat] = [
        0.08, 0.16, 0.28, 0.44, 0.30, 0.62, 0.78, 0.50, 0.36, 0.70, 0.54, 0.32, 0.18, 0.10
    ]
    let usableW = s * 0.70
    let startX = s * 0.15
    let step = usableW / CGFloat(heights.count)
    let barW = step * 0.62

    for (idx, amp) in heights.enumerated() {
        let x = startX + CGFloat(idx) * step + (step - barW) * 0.5
        let halfH = amp * s * 0.36
        let barRect = CGRect(x: x, y: midY - halfH, width: barW, height: halfH * 2)
        let barPath = CGPath(roundedRect: barRect, cornerWidth: barW * 0.45, cornerHeight: barW * 0.45, transform: nil)

        let barColor: NSColor
        if amp >= 0.75 {
            barColor = NSColor(red: 1.00, green: 0.32, blue: 0.34, alpha: 1.0)
        } else if amp >= 0.58 {
            barColor = NSColor(red: 1.00, green: 0.76, blue: 0.20, alpha: 1.0)
        } else {
            barColor = NSColor(red: 0.16, green: 0.90, blue: 0.58, alpha: 1.0)
        }

        cg.saveGState()
        cg.setShadow(offset: .zero, blur: s * 0.025, color: barColor.withAlphaComponent(0.55).cgColor)
        cg.addPath(barPath)
        cg.setFillColor(barColor.cgColor)
        cg.fillPath()
        cg.restoreGState()
    }

    cg.restoreGState()

    // Crisp rim border
    cg.addPath(bgPath)
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
    cg.setLineWidth(max(1.0, s * 0.012))
    cg.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fputs("Failed to encode PNG for size \(pixelSize)\n", stderr)
        exit(1)
    }
    return png
}

var cache: [Int: Data] = [:]
var body = Data()

for (chunkType, px) in icnsEntries {
    let png = cache[px] ?? {
        let data = renderPNGData(pixelSize: px)
        cache[px] = data
        return data
    }()
    let chunkLength = UInt32(8 + png.count).bigEndian
    body.append(contentsOf: chunkType.utf8)
    withUnsafeBytes(of: chunkLength) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data()
let totalLength = UInt32(8 + body.count).bigEndian
icns.append(contentsOf: "icns".utf8)
withUnsafeBytes(of: totalLength) { icns.append(contentsOf: $0) }
icns.append(body)

try icns.write(to: outputICNS)
print("Generated \(outputICNS.path) (\(icns.count) bytes)")
