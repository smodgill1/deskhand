// Draws Deskhand's app icon into an .iconset folder: swift icon.swift <out.iconset>
import AppKit

func png(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let k = CGFloat(px) / 1024
    // Standard macOS icon grid: an 824-pt rounded square centred in 1024.
    let body = NSRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185 * k, yRadius: 185 * k)
    NSGradient(starting: NSColor(srgbRed: 0.22, green: 0.56, blue: 1.0, alpha: 1),
               ending: NSColor(srgbRed: 0.36, green: 0.22, blue: 0.86, alpha: 1))!.draw(in: shape, angle: -65)
    // A snapped layout: one tall pane on the left, two stacked on the right.
    let inner = body.insetBy(dx: 150 * k, dy: 165 * k), g = 30 * k, r = 44 * k
    let half = (inner.width - g) / 2, quarter = (inner.height - g) / 2
    let left = NSRect(x: inner.minX, y: inner.minY, width: half, height: inner.height)
    let top = NSRect(x: left.maxX + g, y: inner.minY + quarter + g, width: half, height: quarter)
    let bottom = NSRect(x: left.maxX + g, y: inner.minY, width: half, height: quarter)
    NSColor.white.setFill(); NSBezierPath(roundedRect: left, xRadius: r, yRadius: r).fill()
    NSColor.white.withAlphaComponent(0.78).setFill(); NSBezierPath(roundedRect: top, xRadius: r, yRadius: r).fill()
    NSColor.white.withAlphaComponent(0.5).setFill(); NSBezierPath(roundedRect: bottom, xRadius: r, yRadius: r).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    try png(s).write(to: out.appendingPathComponent("icon_\(s)x\(s).png"))
    try png(s * 2).write(to: out.appendingPathComponent("icon_\(s)x\(s)@2x.png"))
}
