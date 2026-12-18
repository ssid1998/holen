import Foundation

public enum HolenAccentOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case amber
    case cobalt
    case teal

    public static let defaultsKey = "accentOption"
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .amber: "Amber"
        case .cobalt: "Cobalt"
        case .teal: "Spruce Teal"
        }
    }

    public var lightHex: String {
        switch self {
        case .amber: ThemeTokens.accentAmber.light
        case .cobalt: ThemeTokens.accentCobalt.light
        case .teal: ThemeTokens.accentTeal.light
        }
    }

    public var darkHex: String {
        switch self {
        case .amber: ThemeTokens.accentAmber.dark
        case .cobalt: ThemeTokens.accentCobalt.dark
        case .teal: ThemeTokens.accentTeal.dark
        }
    }

    public var textOnLightHex: String {
        switch self {
        case .amber: ThemeTokens.textOnAmber.light
        case .cobalt: ThemeTokens.textOnCobalt.light
        case .teal: ThemeTokens.textOnTeal.light
        }
    }

    public var textOnDarkHex: String {
        switch self {
        case .amber: ThemeTokens.textOnAmber.dark
        case .cobalt: ThemeTokens.textOnCobalt.dark
        case .teal: ThemeTokens.textOnTeal.dark
        }
    }
}

public enum HolenAppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    public static let defaultsKey = "appearanceMode"
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

public struct HexColorPair: Equatable, Sendable {
    public let light: String
    public let dark: String
    public let lightOpacity: Double
    public let darkOpacity: Double

    public init(light: String, dark: String, lightOpacity: Double = 1.0, darkOpacity: Double = 1.0) {
        self.light = light
        self.dark = dark
        self.lightOpacity = lightOpacity
        self.darkOpacity = darkOpacity
    }
}

/// Exact Light/Dark hex tokens locked in UI_UX_SPEC.md §8.1.
public enum ThemeTokens {
    public static let bgPage = HexColorPair(light: "#FFFFFF", dark: "#1E1E1E")
    public static let bgSidebar = HexColorPair(light: "#F6F6F6", dark: "#262626")
    public static let bgSelected = HexColorPair(light: "#E3E3E3", dark: "#363636")
    public static let borderLine = HexColorPair(light: "#E0E0E0", dark: "#363636")
    public static let textPrimary = HexColorPair(light: "#222222", dark: "#DADADA")
    public static let textSecondary = HexColorPair(light: "#5A5A5A", dark: "#BABABA")
    public static let textMuted = HexColorPair(light: "#707070", dark: "#999999")
    public static let progressTrack = HexColorPair(light: "#000000", dark: "#FFFFFF", lightOpacity: 0.14, darkOpacity: 0.16)

    public static let accentAmber = HexColorPair(light: "#B45309", dark: "#F59E0B")
    public static let textOnAmber = HexColorPair(light: "#FFFFFF", dark: "#1E1E1E")
    public static let accentCobalt = HexColorPair(light: "#1D4ED8", dark: "#60A5FA")
    public static let textOnCobalt = HexColorPair(light: "#FFFFFF", dark: "#1E1E1E")
    public static let accentTeal = HexColorPair(light: "#0F766E", dark: "#38C2B4")
    public static let textOnTeal = HexColorPair(light: "#FFFFFF", dark: "#1E1E1E")
}

/// WCAG 2.1 relative luminance and contrast ratio calculations for sRGB hex colors.
public enum WCAGContrast {
    public struct RGB: Equatable, Sendable {
        public let r: Double
        public let g: Double
        public let b: Double
    }

    public static func parseHex(_ hex: String) -> RGB? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return RGB(r: r, g: g, b: b)
    }

    public static func relativeLuminance(of hex: String) -> Double? {
        guard let rgb = parseHex(hex) else { return nil }
        func linearize(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(rgb.r) + 0.7152 * linearize(rgb.g) + 0.0722 * linearize(rgb.b)
    }

    public static func ratio(between hexA: String, and hexB: String) -> Double? {
        guard let l1 = relativeLuminance(of: hexA),
              let l2 = relativeLuminance(of: hexB) else {
            return nil
        }
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}
