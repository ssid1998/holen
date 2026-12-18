import HolenCore
import SwiftUI

/// The thin line icons from the approved HTML preview (ACCENT_PREVIEW.html), drawn on its 16 x 16 grid
/// so the app matches the preview exactly instead of approximating it with SF Symbols.
enum HolenGlyph {
    case allDownloads, active, torrents, completed, media
    case documents, archives, installers, images, video, music, other
    case rules, undoLog, folder
    case resume, pause, stop, delete, clearDone, settings, search
    case inbox, tidy, recent, sidebar, add

    init(category: HolenCore.Category) {
        switch category {
        case .documents: self = .documents
        case .compressed: self = .archives
        case .programs: self = .installers
        case .images: self = .images
        case .video: self = .video
        case .music: self = .music
        case .other: self = .other
        }
    }

    /// The glyph's strokes in a 16 x 16 box.
    fileprivate func path() -> Path {
        var p = Path()
        func line(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat) {
            p.move(to: CGPoint(x: x1, y: y1)); p.addLine(to: CGPoint(x: x2, y: y2))
        }
        func poly(_ points: [(CGFloat, CGFloat)], closed: Bool = false) {
            guard let first = points.first else { return }
            p.move(to: CGPoint(x: first.0, y: first.1))
            for point in points.dropFirst() { p.addLine(to: CGPoint(x: point.0, y: point.1)) }
            if closed { p.closeSubpath() }
        }
        func circle(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) {
            p.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
        }
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) {
            p.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h), cornerSize: CGSize(width: r, height: r))
        }
        let sheet: [(CGFloat, CGFloat)] = [(4, 2), (9, 2), (12, 5), (12, 14), (4, 14)]

        switch self {
        case .allDownloads:
            line(2, 4, 14, 4); line(2, 8, 14, 8); line(2, 12, 14, 12)
        case .active:
            circle(8, 8, 6); line(8, 5, 8, 11); poly([(5.5, 8.5), (8, 11), (10.5, 8.5)])
        case .torrents:
            line(3, 5.5, 13, 5.5); poly([(10.5, 3), (13, 5.5), (10.5, 8)])
            line(13, 10.5, 3, 10.5); poly([(5.5, 8), (3, 10.5), (5.5, 13)])
        case .completed:
            circle(8, 8, 6); poly([(5.5, 8.2), (7.3, 10), (10.7, 6.4)])
        case .media:
            rect(2.5, 3.5, 11, 9, 1.2); poly([(6.8, 6), (10, 8), (6.8, 10)], closed: true)
        case .documents:
            poly(sheet, closed: true); poly([(9, 2), (9, 5), (12, 5)]); line(6, 8, 10, 8); line(6, 11, 10, 11)
        case .archives:
            rect(2.5, 3, 11, 3, 0.8); poly([(3.5, 6), (3.5, 13), (12.5, 13), (12.5, 6)]); line(6.5, 9, 9.5, 9)
        case .installers:
            poly([(8, 2), (13, 4.8), (13, 11.2), (8, 14), (3, 11.2), (3, 4.8)], closed: true)
            poly([(3, 4.8), (8, 7.6), (13, 4.8)]); line(8, 7.6, 8, 14)
        case .images:
            rect(2.5, 3, 11, 10, 1.2); circle(6, 6.5, 1)
            poly([(3, 11.5), (6.2, 8.5), (8.5, 10.5), (10.5, 8.7), (13, 11.5)])
        case .video:
            rect(2.5, 3.5, 11, 9, 1.2); line(5.5, 3.5, 5.5, 12.5); line(10.5, 3.5, 10.5, 12.5)
            line(2.5, 8, 5.5, 8); line(10.5, 8, 13.5, 8)
        case .music:
            poly([(6, 12), (6, 4), (12, 2.5), (12, 10.5)]); circle(4.5, 12, 1.5); circle(10.5, 10.5, 1.5)
        case .other:
            poly(sheet, closed: true); poly([(9, 2), (9, 5), (12, 5)])
        case .rules:
            line(2.5, 5, 4.5, 5); line(7.5, 5, 13.5, 5); circle(6, 5, 1.5)
            line(2.5, 11, 8.5, 11); line(11.5, 11, 13.5, 11); circle(10, 11, 1.5)
        case .undoLog:
            p.move(to: CGPoint(x: 4, y: 6)); p.addLine(to: CGPoint(x: 11, y: 6))
            p.addCurve(to: CGPoint(x: 14, y: 9), control1: CGPoint(x: 12.657, y: 6), control2: CGPoint(x: 14, y: 7.343))
            p.addCurve(to: CGPoint(x: 11, y: 12), control1: CGPoint(x: 14, y: 10.657), control2: CGPoint(x: 12.657, y: 12))
            p.addLine(to: CGPoint(x: 7, y: 12))
            poly([(6, 4), (4, 6), (6, 8)])
        case .folder:
            poly([(2, 4.5), (2, 13), (14, 13), (14, 5.5), (8, 5.5), (6.5, 3.8), (2.7, 3.8), (2, 4.5)], closed: true)
        case .resume:
            poly([(5, 3), (13, 8), (5, 13)], closed: true)
        case .pause:
            line(6, 3, 6, 13); line(10, 3, 10, 13)
        case .stop:
            rect(4, 4, 8, 8, 1)
        case .delete:
            line(4, 4, 12, 12); line(12, 4, 4, 12)
        case .clearDone:
            poly([(3, 5), (13, 5)]); poly([(5, 5), (5, 13), (11, 13), (11, 5)]); poly([(6, 3), (10, 3)])
        case .inbox:
            poly([(2, 9), (4, 3), (12, 3), (14, 9), (14, 13), (2, 13)], closed: true); poly([(2, 9), (6, 9), (7, 10.5), (9, 10.5), (10, 9), (14, 9)])
        case .tidy:
            line(3, 13, 10, 6); line(10, 6, 11.5, 7.5); line(11.5, 7.5, 5, 14)
            line(12, 2, 12, 4.5); line(10.75, 3.25, 13.25, 3.25); line(5, 2.5, 5, 4); line(4.25, 3.25, 5.75, 3.25)
        case .recent:
            circle(8, 8, 6); poly([(8, 4.5), (8, 8), (10.5, 9.5)])
        case .sidebar:
            rect(2, 3, 12, 10, 2); line(6, 3, 6, 13)
        case .settings:
            // Runeicons "normal/tools/settings" (Apache 2.0): 6-tooth outline gear, 24 x 24 artwork scaled onto our 16 grid.
            p = Self.svgPath(Self.settingsGearPath, scale: 16.0 / 24.0)
        case .search:
            // Runeicons "normal/tools/search" (Apache 2.0), same family and stroke ratio as the gear.
            p = Self.svgPath(Self.searchPath, scale: 16.0 / 24.0)
        case .add:
            line(8, 3, 8, 13); line(3, 8, 13, 8)
        }
        return p
    }

    private static let searchPath = "M20.9999 21.0002L16.6599 16.6602M19 11C19 15.4183 15.4183 19 11 19C6.58172 19 3 15.4183 3 11C3 6.58172 6.58172 3 11 3C15.4183 3 19 6.58172 19 11Z"
    private static let settingsGearPath = "M9.67106 4.13615C9.72616 3.55649 9.99539 3.0182 10.4262 2.62643C10.8569 2.23467 11.4183 2.01758 12.0006 2.01758C12.5828 2.01758 13.1442 2.23467 13.575 2.62643C14.0057 3.0182 14.275 3.55649 14.3301 4.13615C14.3632 4.51061 14.486 4.87157 14.6882 5.18849C14.8904 5.50541 15.1659 5.76896 15.4915 5.95683C15.8171 6.1447 16.1832 6.25135 16.5588 6.26777C16.9343 6.28419 17.3083 6.20989 17.6491 6.05115C18.1782 5.81093 18.7777 5.77617 19.3311 5.95364C19.8844 6.1311 20.3519 6.5081 20.6426 7.01126C20.9333 7.51441 21.0263 8.10772 20.9037 8.67572C20.7811 9.24372 20.4515 9.74577 19.9791 10.0842C19.6714 10.3 19.4203 10.5868 19.247 10.9202C19.0736 11.2536 18.9831 11.6239 18.9831 11.9997C18.9831 12.3754 19.0736 12.7457 19.247 13.0791C19.4203 13.4125 19.6714 13.6993 19.9791 13.9152C20.4515 14.2535 20.7811 14.7556 20.9037 15.3236C21.0263 15.8916 20.9333 16.4849 20.6426 16.988C20.3519 17.4912 19.8844 17.8682 19.3311 18.0457C18.7777 18.2231 18.1782 18.1884 17.6491 17.9482C17.3083 17.7894 16.9343 17.7151 16.5588 17.7315C16.1832 17.7479 15.8171 17.8546 15.4915 18.0425C15.1659 18.2303 14.8904 18.4939 14.6882 18.8108C14.486 19.1277 14.3632 19.4887 14.3301 19.8632C14.275 20.4428 14.0057 20.9811 13.575 21.3729C13.1442 21.7646 12.5828 21.9817 12.0006 21.9817C11.4183 21.9817 10.8569 21.7646 10.4262 21.3729C9.99539 20.9811 9.72616 20.4428 9.67106 19.8632C9.638 19.4886 9.51516 19.1275 9.31293 18.8104C9.11069 18.4934 8.83503 18.2298 8.50929 18.0419C8.18355 17.854 7.81733 17.7474 7.44164 17.7311C7.06595 17.7147 6.69186 17.7892 6.35106 17.9482C5.82195 18.1884 5.22239 18.2231 4.66906 18.0457C4.11573 17.8682 3.64823 17.4912 3.35754 16.988C3.06685 16.4849 2.97377 15.8916 3.09642 15.3236C3.21907 14.7556 3.54866 14.2535 4.02106 13.9152C4.32868 13.6993 4.57979 13.4125 4.75315 13.0791C4.92651 12.7457 5.01701 12.3754 5.01701 11.9997C5.01701 11.6239 4.92651 11.2536 4.75315 10.9202C4.57979 10.5868 4.32868 10.3 4.02106 10.0842C3.54932 9.7456 3.22031 9.24375 3.09796 8.67613C2.97561 8.10852 3.06867 7.51569 3.35904 7.01286C3.64942 6.51004 4.11637 6.13313 4.66915 5.95539C5.22193 5.77766 5.82104 5.81179 6.35006 6.05115C6.69082 6.20989 7.0648 6.28419 7.44036 6.26777C7.81592 6.25135 8.18199 6.1447 8.5076 5.95683C8.8332 5.76896 9.10875 5.50541 9.31093 5.18849C9.5131 4.87157 9.63594 4.51061 9.66906 4.13615M15 12C15 13.6569 13.6569 15 12 15C10.3431 15 9 13.6569 9 12C9 10.3431 10.3431 9 12 9C13.6569 9 15 10.3431 15 12Z"

    /// Minimal SVG path reader for absolute M, L, C and Z commands (all the artwork here uses).
    private static func svgPath(_ d: String, scale: CGFloat) -> Path {
        var path = Path()
        var tokens: [String] = []
        var number = ""
        func flush() { if !number.isEmpty { tokens.append(number); number = "" } }
        for ch in d {
            if ch.isLetter { flush(); tokens.append(String(ch)) }
            else if ch == "," || ch == " " { flush() }
            else if ch == "-" { flush(); number.append(ch) }
            else { number.append(ch) }
        }
        flush()
        var i = 0
        var command = ""
        func next() -> CGFloat { defer { i += 1 }; return CGFloat(Double(tokens[i]) ?? 0) * scale }
        while i < tokens.count {
            if let first = tokens[i].first, first.isLetter { command = tokens[i]; i += 1 }
            switch command {
            case "M": path.move(to: CGPoint(x: next(), y: next())); command = "L"
            case "L": path.addLine(to: CGPoint(x: next(), y: next()))
            case "C":
                let c1 = CGPoint(x: next(), y: next()), c2 = CGPoint(x: next(), y: next()), end = CGPoint(x: next(), y: next())
                path.addCurve(to: end, control1: c1, control2: c2)
            case "Z", "z": path.closeSubpath()
            default: i += 1
            }
        }
        return path
    }
}

/// Draws a `HolenGlyph` at the given point size with the preview's 1.6 stroke (scaled with the icon).
struct HolenIcon: View {
    let glyph: HolenGlyph
    var size: CGFloat = 14
    var lineWidth: CGFloat = 1.6

    var body: some View {
        GlyphShape(glyph: glyph)
            .stroke(style: StrokeStyle(lineWidth: lineWidth * size / 16, lineCap: .round, lineJoin: .round))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct GlyphShape: Shape {
    let glyph: HolenGlyph

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 16
        return glyph.path().applying(CGAffineTransform(scaleX: scale, y: scale))
    }
}
