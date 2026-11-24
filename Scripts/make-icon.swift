// Draws Cairn's app icon (three stacked stones on a warm tile) and writes
// Resources/AppIcon.icns. Original art, generated in code:
//   swift Scripts/make-icon.swift
import AppKit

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
    let stones: [(CGFloat, CGFloat, CGFloat, CGFloat, NSColor)] = [
        (0.24, 0.22, 0.52, 0.17, NSColor(srgbRed: 0.27, green: 0.44, blue: 0.42, alpha: 1)),
        (0.31, 0.39, 0.38, 0.15, NSColor(srgbRed: 0.36, green: 0.56, blue: 0.53, alpha: 1)),
        (0.38, 0.54, 0.24, 0.13, NSColor(srgbRed: 0.47, green: 0.66, blue: 0.63, alpha: 1)),
        (0.44, 0.67, 0.12, 0.08, NSColor(srgbRed: 0.83, green: 0.62, blue: 0.42, alpha: 1)),
    ]
    for (x, y, w, h, c) in stones {
        c.setFill()
        NSBezierPath(ovalIn: NSRect(x: s * x, y: s * y, width: s * w, height: s * h)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("Cairn.iconset")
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
