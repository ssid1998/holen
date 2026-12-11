import AppKit

// Usage: swift scripts/make-icon.swift <output.iconset>
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ pixels: Int) -> Data {
    let s = CGFloat(pixels)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.1
    let tile = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(colors: [NSColor(red: 0.20, green: 0.55, blue: 1, alpha: 1), NSColor(red: 0.05, green: 0.30, blue: 0.85, alpha: 1)])!
        .draw(in: shape, angle: -90)
    NSColor.white.setFill()
    NSColor.white.setStroke()
    let cx = s / 2, w = tile.width
    let stem = NSBezierPath()
    stem.lineWidth = w * 0.11
    stem.lineCapStyle = .round
    stem.move(to: NSPoint(x: cx, y: tile.maxY - w * 0.2))
    stem.line(to: NSPoint(x: cx, y: tile.minY + w * 0.42))
    stem.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: cx - w * 0.22, y: tile.minY + w * 0.47))
    head.line(to: NSPoint(x: cx + w * 0.22, y: tile.minY + w * 0.47))
    head.line(to: NSPoint(x: cx, y: tile.minY + w * 0.25))
    head.close()
    head.fill()
    let tray = NSBezierPath(roundedRect: NSRect(x: cx - w * 0.3, y: tile.minY + w * 0.13, width: w * 0.6, height: w * 0.07),
                            xRadius: w * 0.035, yRadius: w * 0.035)
    tray.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
