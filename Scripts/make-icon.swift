// Draws Kaimara's app icon (a signpost with two boards, on a warm tile) and
// writes Resources/AppIcon.icns. Original art, generated in code:
//   swift Scripts/make-icon.swift
import AppKit

/// A board with one pointed end; coordinates are fractions of the icon, y up.
func board(_ s: CGFloat, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, right: Bool) -> NSBezierPath {
    let r = NSRect(x: s * x, y: s * y, width: s * w, height: s * h)
    let tip = r.height * 0.55
    let p = NSBezierPath()
    if right {
        p.move(to: NSPoint(x: r.minX, y: r.minY)); p.line(to: NSPoint(x: r.maxX - tip, y: r.minY))
        p.line(to: NSPoint(x: r.maxX, y: r.midY)); p.line(to: NSPoint(x: r.maxX - tip, y: r.maxY))
        p.line(to: NSPoint(x: r.minX, y: r.maxY))
    } else {
        p.move(to: NSPoint(x: r.maxX, y: r.minY)); p.line(to: NSPoint(x: r.minX + tip, y: r.minY))
        p.line(to: NSPoint(x: r.minX, y: r.midY)); p.line(to: NSPoint(x: r.minX + tip, y: r.maxY))
        p.line(to: NSPoint(x: r.maxX, y: r.maxY))
    }
    p.close()
    p.lineJoinStyle = .round
    p.lineWidth = r.height * 0.18
    return p
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let tile = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let path = NSBezierPath(roundedRect: tile, xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(starting: NSColor(srgbRed: 0.98, green: 0.96, blue: 0.93, alpha: 1),
               ending: NSColor(srgbRed: 0.91, green: 0.88, blue: 0.83, alpha: 1))!.draw(in: path, angle: -90)
    let deep = NSColor(srgbRed: 0.27, green: 0.44, blue: 0.42, alpha: 1)
    let mid = NSColor(srgbRed: 0.36, green: 0.56, blue: 0.53, alpha: 1)
    let warm = NSColor(srgbRed: 0.83, green: 0.62, blue: 0.42, alpha: 1)
    // The ground, the post, then the two boards.
    NSColor(srgbRed: 0.27, green: 0.44, blue: 0.42, alpha: 0.22).setFill()
    NSBezierPath(ovalIn: NSRect(x: s * 0.37, y: s * 0.205, width: s * 0.26, height: s * 0.045)).fill()
    warm.setFill()
    NSBezierPath(roundedRect: NSRect(x: s * 0.475, y: s * 0.225, width: s * 0.05, height: s * 0.56), xRadius: s * 0.025, yRadius: s * 0.025).fill()
    for (p, c) in [(board(s, x: 0.36, y: 0.585, w: 0.36, h: 0.125, right: true), deep),
                   (board(s, x: 0.27, y: 0.405, w: 0.34, h: 0.115, right: false), mid)] {
        c.setFill(); c.setStroke()
        p.fill(); p.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Kaimara.iconset")
try? fm.removeItem(at: set)
try! fm.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try! render(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try! render(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "Resources/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print("wrote Resources/AppIcon.icns")
