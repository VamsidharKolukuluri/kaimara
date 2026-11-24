import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import PDFTone

/// Builds one-page PDFs in memory with CoreGraphics.
enum FixturePDF {
    static let page = CGRect(x: 0, y: 0, width: 400, height: 500)

    static func make(_ draw: (CGContext) -> Void) -> CGPDFPage {
        let data = NSMutableData()
        var box = page
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        draw(ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return CGPDFDocument(CGDataProvider(data: data as CFData)!)!.page(at: 1)!
    }

    static func text(_ ctx: CGContext, _ s: String, at p: CGPoint) {
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let attr = NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
        ctx.textPosition = p
        CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
    }

    static func image(width: Int = 8, height: Int = 8) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// A hand-written PDF whose content stream paints an inline image
    /// (CoreGraphics never emits BI/ID/EI itself).
    static func inlineImagePage() -> CGPDFPage {
        let content = "q 100 0 0 50 30 40 cm BI /W 2 /H 2 /CS /G /BPC 8 ID \u{00}\u{7F}\u{7F}\u{FF} EI Q\n"
        let contentBytes = Array(content.unicodeScalars.map { UInt8($0.value) })
        var objects: [[UInt8]] = []
        objects.append(Array("<< /Type /Catalog /Pages 2 0 R >>".utf8))
        objects.append(Array("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8))
        objects.append(Array("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 500] /Contents 4 0 R /Resources << >> >>".utf8))
        objects.append(Array("<< /Length \(contentBytes.count) >>\nstream\n".utf8) + contentBytes + Array("\nendstream".utf8))
        var out = Array("%PDF-1.4\n".utf8)
        var offsets: [Int] = []
        for (i, o) in objects.enumerated() {
            offsets.append(out.count)
            out += Array("\(i + 1) 0 obj\n".utf8) + o + Array("\nendobj\n".utf8)
        }
        let xref = out.count
        out += Array("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8)
        for off in offsets { out += Array(String(format: "%010d 00000 n \n", off).utf8) }
        out += Array("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8)
        return CGPDFDocument(CGDataProvider(data: Data(out) as CFData)!)!.page(at: 1)!
    }
}

@Suite struct ImageRegionTests {
    func approx(_ a: CGRect, _ b: CGRect, _ tol: CGFloat = 0.5) -> Bool {
        abs(a.minX - b.minX) < tol && abs(a.minY - b.minY) < tol && abs(a.width - b.width) < tol && abs(a.height - b.height) < tol
    }

    @Test func textOnlyHasNoImages() {
        let page = FixturePDF.make { FixturePDF.text($0, "Hello, plain text", at: CGPoint(x: 40, y: 400)) }
        let r = ImageRegions.scan(page)
        #expect(r.rects.isEmpty)
        #expect(!r.isScanned)
    }

    @Test func textAndImage() throws {
        let page = FixturePDF.make { ctx in
            FixturePDF.text(ctx, "Caption", at: CGPoint(x: 40, y: 420))
            ctx.draw(FixturePDF.image(), in: CGRect(x: 50, y: 100, width: 200, height: 120))
        }
        let r = ImageRegions.scan(page)
        #expect(r.rects.count == 1)
        #expect(approx(try #require(r.rects.first), CGRect(x: 50, y: 100, width: 200, height: 120)))
        #expect(!r.isScanned)
    }

    @Test func rotatedAndScaledImage() throws {
        let page = FixturePDF.make { ctx in
            ctx.saveGState()
            ctx.translateBy(x: 200, y: 250)
            ctx.rotate(by: .pi / 2)
            ctx.scaleBy(x: 2, y: 1)
            ctx.draw(FixturePDF.image(), in: CGRect(x: 0, y: 0, width: 50, height: 40))
            ctx.restoreGState()
        }
        let r = try #require(ImageRegions.scan(page).rects.first)
        // 50x40 scaled to 100x40, then rotated 90°: 40 wide, 100 tall, left of x=200.
        #expect(approx(r, CGRect(x: 160, y: 250, width: 40, height: 100)), "\(r)")
    }

    @Test func inlineImage() throws {
        let r = ImageRegions.scan(FixturePDF.inlineImagePage())
        #expect(r.rects.count == 1, "\(r.rects)")
        #expect(approx(try #require(r.rects.first), CGRect(x: 30, y: 40, width: 100, height: 50)))
    }

    @Test func scannedPageDetected() {
        let page = FixturePDF.make { ctx in ctx.draw(FixturePDF.image(), in: FixturePDF.page) }
        #expect(ImageRegions.scan(page).isScanned)
    }

    @Test func stateRestoredAfterQ() throws {
        let page = FixturePDF.make { ctx in
            ctx.saveGState(); ctx.scaleBy(x: 3, y: 3); ctx.restoreGState()
            ctx.draw(FixturePDF.image(), in: CGRect(x: 10, y: 10, width: 20, height: 20))
        }
        #expect(approx(try #require(ImageRegions.scan(page).rects.first), CGRect(x: 10, y: 10, width: 20, height: 20)))
    }
}

@Suite struct ToneMapTests {
    let dusk = ToneMap(background: .init(0x1B / 255.0, 0x1F / 255.0, 0x27 / 255.0), text: .init(0xD9 / 255.0, 0xDD / 255.0, 0xE4 / 255.0))

    func close(_ a: ToneMap.RGB, _ b: ToneMap.RGB, _ tol: Double = 2 / 255) -> Bool {
        abs(a.r - b.r) < tol && abs(a.g - b.g) < tol && abs(a.b - b.b) < tol
    }

    @Test func whiteBecomesBackgroundBlackBecomesText() {
        #expect(close(dusk.map(.init(1, 1, 1)), dusk.background))
        #expect(close(dusk.map(.init(0, 0, 0)), dusk.text))
    }

    @Test func saturatedColoursKeepHue() {
        for c in [ToneMap.RGB(0, 0, 0.8), ToneMap.RGB(0.8, 0.1, 0.1), ToneMap.RGB(0.1, 0.5, 0.1)] {
            let m = dusk.map(c)
            var d = abs(ToneMap.hue(m) - ToneMap.hue(c))
            d = min(d, 360 - d)
            #expect(d < 20, "hue drift \(d) for \(c)")
        }
        // Dark blue ink becomes lighter on the dark background.
        let blue = dusk.map(.init(0, 0, 0.6))
        #expect(ToneMap.oklab(blue).0 > ToneMap.oklab(.init(0, 0, 0.6)).0)
    }

    @Test func midGreyStaysBetween() {
        let g = dusk.map(.init(0.5, 0.5, 0.5))
        let l = ToneMap.oklab(g).0
        #expect(l > ToneMap.oklab(dusk.background).0 && l < ToneMap.oklab(dusk.text).0)
    }

    @Test func cubeHasExpectedSize() {
        #expect(dusk.cubeData(dimension: 16).count == 16 * 16 * 16 * 4 * MemoryLayout<Float>.size)
    }
}
