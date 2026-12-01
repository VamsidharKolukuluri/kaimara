// Draws Kaimara's app icon (the K of the wordmark on a warm tile) and writes
// Resources/AppIcon.icns. Original art, generated in code:
//   swift Scripts/make-icon.swift
import AppKit

/// The K as four-cornered pieces, on a 100-unit cap height, y down (the same
/// shapes as Scripts/make-brand.py and the mark drawn in the app).
let k: [[(CGFloat, CGFloat)]] = [
    [(10, 0), (42, 0), (42, 100), (10, 100)],
    [(0, 0), (52, 0), (52, 17), (0, 17)], [(0, 83), (52, 83), (52, 100), (0, 100)],
    [(36, 60), (74, 15), (93, 15), (38, 80)],
    [(64, 0), (103, 0), (103, 17), (64, 17)],
    [(53, 63), (71, 40), (108, 83), (76, 83)],
    [(67, 83), (114, 83), (114, 100), (67, 100)],
]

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
    // The letter: 43% of the icon tall, centred (drawing space has y up, the letter y down).
    let unit = s * 0.43 / 100
    let left = (s - 114 * unit) / 2, top = (s + 100 * unit) / 2
    let letter = NSBezierPath()
    for shape in k {
        for (n, point) in shape.enumerated() {
            let p = NSPoint(x: left + point.0 * unit, y: top - point.1 * unit)
            if n == 0 { letter.move(to: p) } else { letter.line(to: p) }
        }
        letter.close()
    }
    let teal = NSColor(srgbRed: 0.27, green: 0.44, blue: 0.42, alpha: 1)
    teal.setFill(); teal.setStroke()
    letter.lineJoinStyle = .round
    letter.lineWidth = 1.6 * unit
    letter.windingRule = .nonZero
    letter.fill(); letter.stroke()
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
