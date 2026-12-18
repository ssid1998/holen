import AppKit
import CoreText
import HolenOrganizer
import SwiftUI

extension Color {
    init(hex: String, opacity: Double = 1.0) {
        let rgb = WCAGContrast.parseHex(hex)
        self.init(.sRGB, red: rgb?.r ?? 0, green: rgb?.g ?? 0, blue: rgb?.b ?? 0, opacity: opacity)
    }

    init(pair: HexColorPair, scheme: ColorScheme) {
        let hex = scheme == .dark ? pair.dark : pair.light
        let alpha = scheme == .dark ? pair.darkOpacity : pair.lightOpacity
        self.init(hex: hex, opacity: alpha)
    }
}

extension HolenAccentOption {
    func color(for scheme: ColorScheme) -> Color {
        Color(hex: scheme == .dark ? darkHex : lightHex)
    }

    func textOnAccent(for scheme: ColorScheme) -> Color {
        Color(hex: scheme == .dark ? textOnDarkHex : textOnLightHex)
    }
}

extension HolenAppearanceMode {
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Centralized Gist-inspired theme tokens, font bundling, SF Symbols map, and layout metrics (§8).
enum Theme {
    // MARK: - Surface & Text Tokens
    static func bgPage(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.bgPage, scheme: scheme) }
    static func bgSidebar(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.bgSidebar, scheme: scheme) }
    static func bgSelected(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.bgSelected, scheme: scheme) }
    static func borderLine(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.borderLine, scheme: scheme) }
    static func textPrimary(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.textPrimary, scheme: scheme) }
    static func textSecondary(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.textSecondary, scheme: scheme) }
    static func textMuted(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.textMuted, scheme: scheme) }
    static func progressTrack(_ scheme: ColorScheme) -> Color { Color(pair: ThemeTokens.progressTrack, scheme: scheme) }
    static func errorText(_ scheme: ColorScheme) -> Color {
        Color(hex: scheme == .dark ? "#F87171" : "#DC2626")
    }

    static func accent(_ option: HolenAccentOption, scheme: ColorScheme) -> Color {
        option.color(for: scheme)
    }

    static func textOnAccent(_ option: HolenAccentOption, scheme: ColorScheme) -> Color {
        option.textOnAccent(for: scheme)
    }

    // MARK: - Layout Metrics (§8.4)
    enum Metrics {
        static let minWindowWidth: CGFloat = 820
        static let minWindowHeight: CGFloat = 520
        static let sidebarWidth: CGFloat = 210
        static let toolbarHeight: CGFloat = 50
        static let toolbarButtonSize = CGSize(width: 54, height: 36)
        static let toolbarControlHeight: CGFloat = 32
        static let toolbarControlRadius: CGFloat = 8
        static let columnHeaderHeight: CGFloat = 26
        static let rowMinHeight: CGFloat = 26
        static let rowMaxHeight: CGFloat = 28
        static let sidebarRowHeight: CGFloat = 24
        static let inspectorHeight: CGFloat = 72   // also the sidebar footer height, so the two divider lines meet
        static let inspectorStatsWidth: CGFloat = 185
        static let popoverWidth: CGFloat = 320
        static let previewSheetWidth: CGFloat = 520
        static let settingsMaxWidth: CGFloat = 640
    }

    // MARK: - SF Symbols Map (§8.3)
    enum Symbols {
        static let resume = "play.fill"
        static let pause = "pause"
        static let stopAll = "stop"
        static let delete = "xmark"
        static let clearDone = "trash"
        static let settings = "gearshape"

        static let allDownloads = "tray.full"
        static let active = "arrow.down.circle"
        static let completed = "checkmark.circle"
        static let media = "play.rectangle"

        static let documents = "doc.text"
        static let archives = "archivebox"
        static let installers = "shippingbox"
        static let images = "photo"
        static let video = "film"
        static let audio = "music.note"
        static let otherFile = "doc"

        static let rules = "slider.horizontal.3"
        static let undoLog = "arrow.uturn.backward"
    }

    // MARK: - Font Bundling & Typography (§8.2)
    private static var fontsRegistered = false
    private static var hasGoogleSans = false

    @MainActor
    static func registerBundledFonts() {
        guard !fontsRegistered else { return }
        fontsRegistered = true

        var candidateURLs: [URL] = []
        if let mainFonts = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") {
            candidateURLs.append(contentsOf: mainFonts)
        }
        if let direct = Bundle.main.url(forResource: "GoogleSans", withExtension: "ttf") {
            candidateURLs.append(direct)
        }
        #if SWIFT_PACKAGE
        if let pkgFonts = Bundle.module.urls(forResourcesWithExtension: "ttf", subdirectory: "Resources/Fonts") {
            candidateURLs.append(contentsOf: pkgFonts)
        }
        if let pkgDirect = Bundle.module.url(forResource: "GoogleSans", withExtension: "ttf", subdirectory: "Fonts") {
            candidateURLs.append(pkgDirect)
        }
        #endif

        for url in candidateURLs {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }

        if NSFont(name: "Google Sans", size: 17) != nil || NSFont(name: "GoogleSans-Regular", size: 17) != nil {
            hasGoogleSans = true
        }
    }

    static func headingFont(size: CGFloat) -> Font {
        // Views can render before applicationDidFinishLaunching, so make sure the bundled fonts are registered.
        MainActor.assumeIsolated { registerBundledFonts() }
        if hasGoogleSans {
            return .custom("Google Sans", size: size).weight(.semibold)
        }
        return .system(size: size, weight: .semibold)
    }

    /// Brand wordmark only ("holen"): Schoolbell Regular. UI text stays on the system font / Google Sans headings.
    static func wordmarkFont(size: CGFloat) -> Font {
        MainActor.assumeIsolated { registerBundledFonts() }
        if NSFont(name: "Schoolbell", size: size) != nil {
            return .custom("Schoolbell", size: size)
        }
        return headingFont(size: size)
    }

    static var sectionHeading: Font { headingFont(size: 17) }
    static var sheetHeading: Font { headingFont(size: 20) }
    static let filenameFont: Font = .system(size: 12, weight: .medium)
    static let bodyFont: Font = .system(size: 12, weight: .regular)
    static let tabularFont: Font = .system(size: 11, weight: .regular).monospacedDigit()
    static let captionFont: Font = .system(size: 11, weight: .regular)
    static let toolbarLabelFont: Font = .system(size: 10, weight: .regular)
}
