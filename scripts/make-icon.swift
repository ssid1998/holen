import AppKit

// Usage: swift scripts/make-icon.swift <output.iconset> [amber|cobalt|teal]
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

// Tile gradient per accent (top, bottom); amber is the shipped Finder icon.
let accents: [String: (NSColor, NSColor)] = [
    "amber": (NSColor(red: 0.851, green: 0.467, blue: 0.024, alpha: 1), NSColor(red: 0.706, green: 0.325, blue: 0.035, alpha: 1)),
    "cobalt": (NSColor(red: 0.145, green: 0.388, blue: 0.922, alpha: 1), NSColor(red: 0.114, green: 0.306, blue: 0.847, alpha: 1)),
    "teal": (NSColor(red: 0.051, green: 0.580, blue: 0.533, alpha: 1), NSColor(red: 0.059, green: 0.463, blue: 0.431, alpha: 1)),
]
let accentName = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "amber"
let gradientColors = accents[accentName] ?? accents["amber"]!

let markPath = "M 256.0 108.0 C 260.5 108.0 262.0 113.0 263.0 124.0 L 272.5 268.0 C 273.5 282.0 280.5 284.5 287.0 273.0 L 315.5 225.0 C 319.0 219.0 325.5 222.5 323.0 229.0 L 304.0 284.0 C 300.5 294.5 305.5 299.5 316.0 295.0 L 405.0 254.0 C 412.5 250.5 416.5 258.5 410.0 264.0 L 277.0 378.0 C 263.5 389.5 248.5 389.5 235.0 378.0 L 102.0 264.0 C 95.5 258.5 99.5 250.5 107.0 254.0 L 196.0 295.0 C 206.5 299.5 211.5 294.5 208.0 284.0 L 189.0 229.0 C 186.5 222.5 193.0 219.0 196.5 225.0 L 225.0 273.0 C 231.5 284.5 238.5 282.0 239.5 268.0 L 249.0 124.0 C 250.0 113.0 251.5 108.0 256.0 108.0 Z"

func render(_ pixels: Int) -> Data {
    let s = CGFloat(pixels)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.1
    let tile = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    // Holen amber (#D97706 to #B45309) with the white Needle Down Burst mark from design/logo/holen-logo-amber.svg.
    NSGradient(colors: [gradientColors.0, gradientColors.1])!
        .draw(in: shape, angle: -90)
    NSColor.white.setFill()
    // The artwork is drawn on a 512 box whose tile is 464 wide; map its centre onto the tile's centre.
    let k = tile.width / 464
    let mark = NSBezierPath()
    var tokens = markPath.split(separator: " ").makeIterator()
    func point() -> NSPoint? {
        guard let x = tokens.next().flatMap({ Double($0) }), let y = tokens.next().flatMap({ Double($0) }) else { return nil }
        return NSPoint(x: tile.midX + (x - 256) * k, y: tile.midY - (y - 256) * k)
    }
    while let command = tokens.next() {
        switch command {
        case "M": if let p = point() { mark.move(to: p) }
        case "L": if let p = point() { mark.line(to: p) }
        case "C":
            if let c1 = point(), let c2 = point(), let p = point() { mark.curve(to: p, controlPoint1: c1, controlPoint2: c2) }
        case "Z": mark.close()
        default: break
        }
    }
    mark.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
