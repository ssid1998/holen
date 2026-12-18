import HolenOrganizer
import SwiftUI

/// The Holen "Needle Down Burst" logo mark (design/logo/holen-logo-mark.svg), drawn from its 512 x 512 path.
struct HolenMarkShape: Shape {
    // Commands use only absolute M, L, C and Z, so a tiny reader is enough.
    private static let source = "M 256.0 108.0 C 260.5 108.0 262.0 113.0 263.0 124.0 L 272.5 268.0 C 273.5 282.0 280.5 284.5 287.0 273.0 L 315.5 225.0 C 319.0 219.0 325.5 222.5 323.0 229.0 L 304.0 284.0 C 300.5 294.5 305.5 299.5 316.0 295.0 L 405.0 254.0 C 412.5 250.5 416.5 258.5 410.0 264.0 L 277.0 378.0 C 263.5 389.5 248.5 389.5 235.0 378.0 L 102.0 264.0 C 95.5 258.5 99.5 250.5 107.0 254.0 L 196.0 295.0 C 206.5 299.5 211.5 294.5 208.0 284.0 L 189.0 229.0 C 186.5 222.5 193.0 219.0 196.5 225.0 L 225.0 273.0 C 231.5 284.5 238.5 282.0 239.5 268.0 L 249.0 124.0 C 250.0 113.0 251.5 108.0 256.0 108.0 Z"

    fileprivate static let path: Path = {
        var path = Path()
        var tokens = source.split(separator: " ").makeIterator()
        func point() -> CGPoint? {
            guard let x = tokens.next(), let y = tokens.next(), let fx = Double(x), let fy = Double(y) else { return nil }
            return CGPoint(x: fx, y: fy)
        }
        while let command = tokens.next() {
            switch command {
            case "M": if let p = point() { path.move(to: p) }
            case "L": if let p = point() { path.addLine(to: p) }
            case "C": if let c1 = point(), let c2 = point(), let p = point() { path.addCurve(to: p, control1: c1, control2: c2) }
            case "Z": path.closeSubpath()
            default: break
            }
        }
        return path
    }()

    func path(in rect: CGRect) -> Path {
        // Fit the artwork's own bounds (about x 95...416, y 108...389 of the 512 box) to the frame.
        let art = Self.path.boundingRect
        let scale = min(rect.width / art.width, rect.height / art.height)
        let dx = rect.midX - art.midX * scale, dy = rect.midY - art.midY * scale
        return Self.path.applying(CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(translationX: dx, y: dy)))
    }
}

/// Mark plus sentence-case "Holen" wordmark in the bundled Schoolbell (16 pt: cap height matches the earlier 17 pt Google Sans).
struct HolenBrandHeader: View {
    let accent: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 7) {
            HolenMarkShape().fill(accent).frame(width: 20, height: 20)
            Text("Holen")
                .font(Theme.wordmarkFont(size: 16))
                .foregroundStyle(Theme.textPrimary(scheme))
                .offset(y: 2) // Align Schoolbell's visible letterforms with the mark.
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Holen")
    }
}

extension HolenAccentOption {
    /// App icon tile gradient (top, bottom): the accent's 600 and 700 steps, matching amber #D97706 to #B45309.
    var iconGradientHex: (top: String, bottom: String) {
        switch self {
        case .amber: ("#D97706", "#B45309")
        case .cobalt: ("#2563EB", "#1D4ED8")
        case .teal: ("#0D9488", "#0F766E")
        }
    }
}

/// The app icon (gradient squircle plus the white mark), laid out like scripts/make-icon.swift so the
/// runtime Dock icon matches the built `.icns` exactly.
struct HolenAppIconArt: View {
    let accent: HolenAccentOption

    var body: some View {
        Canvas { context, size in
            let s = size.width
            let tile = CGRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
            let gradient = accent.iconGradientHex
            context.fill(
                Path(roundedRect: tile, cornerRadius: tile.width * 0.225),
                with: .linearGradient(Gradient(colors: [Color(hex: gradient.top), Color(hex: gradient.bottom)]),
                                      startPoint: CGPoint(x: tile.midX, y: tile.minY), endPoint: CGPoint(x: tile.midX, y: tile.maxY)))
            // The artwork's 512 box maps onto a 464 wide tile, centred.
            let k = tile.width / 464
            let transform = CGAffineTransform(translationX: -256, y: -256)
                .concatenating(CGAffineTransform(scaleX: k, y: k))
                .concatenating(CGAffineTransform(translationX: tile.midX, y: tile.midY))
            context.fill(HolenMarkShape.path.applying(transform), with: .color(.white))
        }
        .frame(width: 512, height: 512)
    }

    /// The Dock icon image for an accent.
    @MainActor static func image(for accent: HolenAccentOption) -> NSImage? {
        let renderer = ImageRenderer(content: HolenAppIconArt(accent: accent))
        renderer.scale = 2
        return renderer.nsImage
    }
}
