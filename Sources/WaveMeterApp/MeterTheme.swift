import AppKit
import SwiftUI

public enum MeterTheme: String, CaseIterable, Identifiable {
    case studioEmerald = "Emerald"
    case cyanScope = "Cyan"
    case amberAnalog = "Amber"

    public var id: String { rawValue }

    public var primaryRGB: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .studioEmerald: return (0.16, 0.89, 0.56)
        case .cyanScope: return (0.14, 0.82, 0.98)
        case .amberAnalog: return (0.98, 0.72, 0.22)
        }
    }

    public var secondaryRGB: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .studioEmerald: return (0.28, 0.68, 1.00)
        case .cyanScope: return (0.62, 0.48, 1.00)
        case .amberAnalog: return (0.98, 0.45, 0.30)
        }
    }

    public var rmsCoreRGB: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .studioEmerald: return (0.52, 0.98, 0.76)
        case .cyanScope: return (0.62, 0.95, 1.00)
        case .amberAnalog: return (1.00, 0.88, 0.52)
        }
    }

    public var primaryColor: Color {
        let c = primaryRGB
        return Color(red: c.0, green: c.1, blue: c.2)
    }

    public var secondaryColor: Color {
        let c = secondaryRGB
        return Color(red: c.0, green: c.1, blue: c.2)
    }

    public var rmsCoreColor: Color {
        let c = rmsCoreRGB
        return Color(red: c.0, green: c.1, blue: c.2)
    }

    public var warnColor: Color {
        Color(red: 1.00, green: 0.76, blue: 0.18)
    }

    public var clipColor: Color {
        Color(red: 1.00, green: 0.26, blue: 0.30)
    }

    public func cgPrimary(alpha: CGFloat = 1.0) -> CGColor {
        let c = primaryRGB
        return CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: alpha)
    }

    public func cgSecondary(alpha: CGFloat = 1.0) -> CGColor {
        let c = secondaryRGB
        return CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: alpha)
    }

    public func cgRmsCore(alpha: CGFloat = 1.0) -> CGColor {
        let c = rmsCoreRGB
        return CGColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: alpha)
    }

    public func cgWarn(alpha: CGFloat = 1.0) -> CGColor {
        CGColor(srgbRed: 1.00, green: 0.76, blue: 0.18, alpha: alpha)
    }

    public func cgClip(alpha: CGFloat = 1.0) -> CGColor {
        CGColor(srgbRed: 1.00, green: 0.26, blue: 0.30, alpha: alpha)
    }

    /// Maps an instantaneous dBFS level to a studio color.
    public func colorForDB(_ db: Double) -> Color {
        if db >= -1.0 {
            return clipColor
        } else if db >= -9.0 {
            return warnColor
        } else {
            return primaryColor
        }
    }
}

enum StudioPalette {
    static let windowBackground = Color(red: 0.065, green: 0.072, blue: 0.088)
    static let panelBackground = Color(red: 0.095, green: 0.105, blue: 0.128)
    static let canvasBackground = Color(red: 0.045, green: 0.052, blue: 0.066)
    static let cgCanvasBackground = CGColor(srgbRed: 0.045, green: 0.052, blue: 0.066, alpha: 1.0)
    static let cgCanvasDivider = CGColor(srgbRed: 0.045, green: 0.052, blue: 0.066, alpha: 0.55)
    static let cgBorder = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.085)
    static let border = Color.white.opacity(0.085)
    static let gridLine = Color.white.opacity(0.065)
    static let gridAxis = Color.white.opacity(0.16)
    static let textPrimary = Color(white: 0.95)
    static let textSecondary = Color(white: 0.58)
    static let textMuted = Color(white: 0.38)
}
