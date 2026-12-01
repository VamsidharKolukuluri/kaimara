// Turns the frames of a scripted walkthrough into a short video: a title
// card, each frame held for its beat with its caption under it, short
// dissolves between them, and an end card.
//   KAIMARA_APPEARANCE=dark KAIMARA_BENCH=1 KAIMARA_SHOT_ONLY=clip-trace KAIMARA_SHOTS=<dir> KAIMARA_OPEN=<repo> build/Kaimara.app/Contents/MacOS/Kaimara
//   swift Scripts/make-clip.swift <dir> <out.mp4> "Trace" "See your code run, one step at a time."
import AppKit
import AVFoundation

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: make-clip.swift <frames-dir> <out.mp4> [title] [line]"); exit(2) }
let dir = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2])
let title = args.count > 3 ? args[3] : "Trace"
let line = args.count > 4 ? args[4] : "See your code run, one step at a time."
let W = 1920, H = 1200, fps: Int32 = 30
let ink = NSColor(srgbRed: 0.106, green: 0.118, blue: 0.145, alpha: 1)
let sand = NSColor(srgbRed: 0.914, green: 0.863, blue: 0.784, alpha: 1)
let dim = NSColor(srgbRed: 0.60, green: 0.62, blue: 0.66, alpha: 1)

struct Beat { let image: NSImage; let hold: Double; let caption: String }
let manifest = try! JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("beats.json"))) as! [[String: Any]]
let beats: [Beat] = manifest.compactMap { b in
    guard let f = b["file"] as? String, let image = NSImage(contentsOf: dir.appendingPathComponent(f)) else { return nil }
    return Beat(image: image, hold: b["hold"] as? Double ?? 0.5, caption: b["caption"] as? String ?? "")
}
guard !beats.isEmpty else { print("no frames in \(dir.path)"); exit(1) }
let wordmark = NSImage(contentsOf: URL(fileURLWithPath: "docs/brand/kaimara-wordmark.svg"))

/// The wordmark's shapes are teal in the file; on the dark cards they are drawn in sand through a mask.
func drawWordmark(width: CGFloat, centerX: CGFloat, y: CGFloat, color: NSColor) {
    guard let wordmark, wordmark.size.width > 0 else { return }
    let h = width * wordmark.size.height / wordmark.size.width
    let r = NSRect(x: centerX - width / 2, y: y, width: width, height: h)
    let tinted = NSImage(size: r.size, flipped: false) { b in
        // The colour first, then the letters as its mask: no trace of the file's own colour at the edges.
        color.set()
        b.fill()
        wordmark.draw(in: b, from: .zero, operation: .destinationIn, fraction: 1)
        return true
    }
    tinted.draw(in: r)
}

func text(_ s: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, centerX: CGFloat, y: CGFloat) {
    let a = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .kern: size * 0.01])
    a.draw(at: NSPoint(x: centerX - a.size().width / 2, y: y))
}

enum Scene { case card(String, String), beat(Beat) }

func draw(_ scene: Scene, alpha: CGFloat) {
    switch scene {
    case .card(let big, let small):
        drawWordmark(width: 760 , centerX: CGFloat(W) / 2, y: CGFloat(H) / 2 + 30, color: sand.withAlphaComponent(alpha))
        text(big, size: 54, weight: .semibold, color: sand.withAlphaComponent(alpha), centerX: CGFloat(W) / 2, y: CGFloat(H) / 2 - 120)
        text(small, size: 30, weight: .regular, color: dim.withAlphaComponent(alpha), centerX: CGFloat(W) / 2, y: CGFloat(H) / 2 - 180)
    case .beat(let b):
        // The window sits above a caption band.
        let band: CGFloat = 132
        let room = NSRect(x: 60, y: band + 20, width: CGFloat(W) - 120, height: CGFloat(H) - band - 60)
        let scale = min(room.width / b.image.size.width, room.height / b.image.size.height)
        let size = NSSize(width: b.image.size.width * scale, height: b.image.size.height * scale)
        b.image.draw(in: NSRect(x: room.midX - size.width / 2, y: room.midY - size.height / 2, width: size.width, height: size.height),
                     from: .zero, operation: .sourceOver, fraction: alpha)
        text(b.caption, size: 38, weight: .medium, color: sand.withAlphaComponent(alpha), centerX: CGFloat(W) / 2, y: 52)
    }
}

func pixelBuffer(_ pool: CVPixelBufferPool, _ body: () -> Void) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
    let buffer = pb!
    CVPixelBufferLockBaseAddress(buffer, [])
    let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: W, height: H, bitsPerComponent: 8,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    ink.setFill()
    NSRect(x: 0, y: 0, width: W, height: H).fill()
    body()
    NSGraphicsContext.restoreGraphicsState()
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
}

try? FileManager.default.removeItem(at: out)
let writer = try! AVAssetWriter(outputURL: out, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_200_000, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
])
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

var frameIndex: Int64 = 0
func emit(_ body: () -> Void) {
    while !input.isReadyForMoreMediaData { usleep(2000) }
    adaptor.append(pixelBuffer(adaptor.pixelBufferPool!, body), withPresentationTime: CMTime(value: frameIndex, timescale: fps))
    frameIndex += 1
}

// Each scene: a short dissolve from the one before, then held.
var scenes: [(Scene, Double)] = [(.card(title, line), 2.2)]
scenes += beats.map { (.beat($0), $0.hold) }
scenes.append((.card(title + ". Built into Kaimara.", "A quiet code editor for the Mac."), 2.8))
var previous: Scene?
for (scene, hold) in scenes {
    let isCard: Bool = { if case .card = scene { return true }; return false }()
    let wasCard: Bool = { if let previous, case .card = previous { return true }; return previous == nil }()
    let fade = isCard || wasCard ? 10 : 4
    for f in 1...fade {
        let t = CGFloat(f) / CGFloat(fade + 1)
        emit { if let previous { draw(previous, alpha: 1 - t) }; draw(scene, alpha: t) }
    }
    for _ in 0..<max(1, Int(hold * Double(fps)) - fade) { emit { draw(scene, alpha: 1) } }
    previous = scene
}
for f in 1...10 { emit { if let previous { draw(previous, alpha: 1 - CGFloat(f) / 10) } } }

input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
print(writer.status == .completed ? "wrote \(out.path)  (\(String(format: "%.1f", Double(frameIndex) / Double(fps))) s)" : "failed: \(String(describing: writer.error))")
