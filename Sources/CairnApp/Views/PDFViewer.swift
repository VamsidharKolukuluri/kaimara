import AppKit
import CoreImage
import PDFKit
import PDFTone
import SwiftUI

/// How PDF pages are drawn. View-only: the file is never modified.
enum PDFTone_Mode: String, CaseIterable {
    case original = "Original", matchTheme = "Match Theme", light = "Light"
}

/// Re-tones pages for dark themes: renders the page, maps its colours through
/// a hue-preserving OKLab lightness inversion (a Core Image colour cube), then
/// paints the original pixels back inside every image's rect so photos are
/// untouched. Scanned pages (one page-sized image) get a gentle dim instead.
final class TonedPDFPage: PDFPage {
    private static let lock = NSLock()
    nonisolated(unsafe) static var tone: ToneMap?
    nonisolated(unsafe) private static var filter: CIFilter?
    nonisolated(unsafe) private static var cache: [(key: String, image: CGImage)] = []
    nonisolated(unsafe) private static var generation = 0
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var regions: ImageRegions.Result?

    static func setTone(_ t: ToneMap?) {
        lock.lock(); defer { lock.unlock() }
        guard t != tone else { return }
        tone = t
        cache.removeAll()
        generation += 1
        if let t {
            let f = CIFilter(name: "CIColorCubeWithColorSpace")!
            f.setValue(32, forKey: "inputCubeDimension")
            f.setValue(t.cubeData(dimension: 32), forKey: "inputCubeData")
            f.setValue(CGColorSpace(name: CGColorSpace.sRGB)!, forKey: "inputColorSpace")
            filter = f
        } else {
            filter = nil
        }
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        TonedPDFPage.lock.lock()
        let active = TonedPDFPage.tone != nil
        let gen = TonedPDFPage.generation
        TonedPDFPage.lock.unlock()
        guard active, let cgPage = pageRef else { super.draw(with: box, to: context); return }
        if regions == nil { regions = ImageRegions.scan(cgPage) }
        let regions = regions!
        let b = bounds(for: box)
        let size = (rotation % 180 == 0) ? b.size : CGSize(width: b.height, height: b.width)

        if regions.isScanned {
            super.draw(with: box, to: context)
            context.setFillColor(CGColor(gray: 0, alpha: 0.22))
            context.fill(CGRect(origin: .zero, size: size))
            return
        }

        let t = context.userSpaceToDeviceSpaceTransform
        let deviceScale = max(1, hypot(t.a, t.b))
        // Bucket the scale so zooming reuses renders; cap the bitmap size.
        let scale = min((deviceScale * 4).rounded(.up) / 4, 2400 / max(size.width, size.height))
        let key = "\(gen)|\(ObjectIdentifier(self).hashValue)|\(box.rawValue)|\(scale)"
        guard let toned = TonedPDFPage.cached(key) ?? render(box: box, size: size, scale: scale, key: key) else {
            super.draw(with: box, to: context); return
        }
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(toned, in: CGRect(origin: .zero, size: size))
        context.restoreGState()
        // Photos and figures keep their original pixels.
        let toBox = transform(for: box)
        for r in regions.rects {
            context.saveGState()
            context.clip(to: r.applying(toBox))
            super.draw(with: box, to: context)
            context.restoreGState()
        }
    }

    private static func cached(_ key: String) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard let i = cache.firstIndex(where: { $0.key == key }) else { return nil }
        let hit = cache.remove(at: i)
        cache.append(hit)
        return hit.image
    }

    private func render(box: PDFDisplayBox, size: CGSize, scale: CGFloat, key: String) -> CGImage? {
        let w = Int(size.width * scale), h = Int(size.height * scale)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        super.draw(with: box, to: ctx)
        guard let raw = ctx.makeImage() else { return nil }
        TonedPDFPage.lock.lock()
        let f = TonedPDFPage.filter?.copy() as? CIFilter
        TonedPDFPage.lock.unlock()
        guard let f else { return nil }
        f.setValue(CIImage(cgImage: raw), forKey: kCIInputImageKey)
        guard let out = f.outputImage, let img = TonedPDFPage.ciContext.createCGImage(out, from: out.extent) else { return nil }
        TonedPDFPage.lock.lock()
        TonedPDFPage.cache.append((key, img))
        // Small LRU: a few pages at screen resolution, never the whole document.
        if TonedPDFPage.cache.count > 6 { TonedPDFPage.cache.removeFirst() }
        TonedPDFPage.lock.unlock()
        return img
    }
}

final class TonedDocumentDelegate: NSObject, PDFDocumentDelegate {
    func classForPage() -> AnyClass { TonedPDFPage.self }
}

struct PDFViewer: View {
    let url: URL
    @EnvironmentObject var theme: ThemeStore
    @AppStorage("pdf.mode") private var modeRaw = PDFTone_Mode.matchTheme.rawValue
    @State private var controller = PDFController()
    @State private var search = ""
    @State private var pageText = ""

    var body: some View {
        let p = theme.palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { controller.view.zoomOut(nil) } label: { Image(systemName: "minus.magnifyingglass") }
                Button { controller.view.zoomIn(nil) } label: { Image(systemName: "plus.magnifyingglass") }
                Button("Fit Width") { controller.fitWidth() }
                TextField("Page", text: $pageText).frame(width: 44).textFieldStyle(.roundedBorder)
                    .onSubmit { if let n = Int(pageText) { controller.go(toPage: n) } }
                Text("of \(controller.pageCount)").foregroundStyle(p.dim)
                Spacer()
                TextField("Find", text: $search).textFieldStyle(.roundedBorder).frame(width: 160)
                    .onSubmit { controller.find(search) }
                Picker("", selection: $modeRaw) {
                    ForEach(PDFTone_Mode.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                }
                .labelsHidden().fixedSize()
                Button(controller.editorURL == nil ? "Open in Preview" : "Open in PDF Editor") { controller.openExternally() }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(.system(size: 11.5))
            .padding(.horizontal, 12).padding(.vertical, 6)
            Rectangle().fill(p.hairline).frame(height: 1)
            PDFKitHost(controller: controller, url: url)
        }
        .onAppear { applyTone() }
        .onChange(of: modeRaw) { applyTone() }
        .onChange(of: p.theme.id) { applyTone() }
    }

    private func applyTone() {
        let p = theme.palette
        let mode = PDFTone_Mode(rawValue: modeRaw) ?? .matchTheme
        let dark = mode == .matchTheme && p.theme.appearance == .dark
        if dark {
            func rgb(_ c: NSColor) -> ToneMap.RGB {
                let s = c.usingColorSpace(.sRGB) ?? c
                return .init(Double(s.redComponent), Double(s.greenComponent), Double(s.blueComponent))
            }
            // Slightly lower contrast than the editor text, so pages feel natural.
            let text = p.text.blended(withFraction: 0.08, of: p.background) ?? p.text
            TonedPDFPage.setTone(ToneMap(background: rgb(p.background), text: rgb(text)))
        } else {
            TonedPDFPage.setTone(nil)
        }
        controller.view.backgroundColor = dark ? p.background : (p.theme.appearance == .dark ? p.background : NSColor(white: 0.94, alpha: 1))
        controller.redraw()
    }
}

@Observable
final class PDFController {
    let view = PDFView()
    let thumbnails = PDFThumbnailView()
    private let delegate = TonedDocumentDelegate()
    var pageCount = 0
    private var lastFind: PDFSelection?
    let editorURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.example.pdfeditor")

    init() {
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.pageShadowsEnabled = false
        thumbnails.pdfView = view
        thumbnails.thumbnailSize = NSSize(width: 56, height: 72)
        thumbnails.backgroundColor = .clear
    }

    func load(_ url: URL) {
        guard view.document?.documentURL != url else { return }
        // Pages are created lazily, so setting the delegate right after opening
        // (before any page is touched) makes PDFKit instantiate TonedPDFPage.
        guard let doc = PDFDocument(url: url) else { return }
        doc.delegate = delegate
        view.document = doc
        pageCount = doc.pageCount
        view.goToFirstPage(nil)
    }

    func redraw() {
        guard let d = view.document else { return }
        // Keep the reading position (a destination keeps the point within the page).
        let dest = view.currentDestination
        view.document = nil
        view.document = d
        if let dest { view.go(to: dest) } else { view.goToFirstPage(nil) }
    }

    func fitWidth() {
        view.autoScales = false
        guard let page = view.currentPage else { return }
        let w = page.bounds(for: view.displayBox).width
        view.scaleFactor = (view.bounds.width - 40) / w
    }

    func go(toPage n: Int) {
        guard let d = view.document, n >= 1, n <= d.pageCount, let page = d.page(at: n - 1) else { return }
        view.go(to: page)
    }

    func find(_ text: String) {
        guard let d = view.document, !text.isEmpty else { return }
        let sel = d.findString(text, fromSelection: lastFind, withOptions: [.caseInsensitive])
            ?? d.findString(text, fromSelection: nil, withOptions: [.caseInsensitive])
        lastFind = sel
        if let sel {
            view.setCurrentSelection(sel, animate: !Motion.reduce)
            view.go(to: sel)
        }
    }

    func openExternally() {
        guard let url = view.document?.documentURL else { return }
        if let app = editorURL {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else if let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
            NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

struct PDFKitHost: NSViewRepresentable {
    let controller: PDFController
    let url: URL

    func makeNSView(context: Context) -> NSSplitView {
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        let thumbs = controller.thumbnails
        thumbs.frame = NSRect(x: 0, y: 0, width: 84, height: 400)
        split.addArrangedSubview(thumbs)
        split.addArrangedSubview(controller.view)
        split.setHoldingPriority(.defaultHigh, forSubviewAt: 0)
        controller.load(url)
        DispatchQueue.main.async { split.setPosition(84, ofDividerAt: 0) }
        return split
    }

    func updateNSView(_ nsView: NSSplitView, context: Context) {}
}
