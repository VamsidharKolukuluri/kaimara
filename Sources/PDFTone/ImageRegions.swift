import CoreGraphics
import Foundation

/// Finds where raster images are painted on a PDF page by scanning its
/// content stream with CGPDFScanner: tracks the CTM through `q`/`Q`/`cm`,
/// records the unit square mapped by the CTM at each `Do` of an Image XObject
/// (recursing into Form XObjects) and at each inline image (`BI … ID … EI`).
/// Rects are in PDF user space (the page's default coordinate system).
public enum ImageRegions {
    public struct Result: Sendable, Equatable {
        public var rects: [CGRect]
        /// True when one image covers almost the whole page (a scanned page).
        public var isScanned: Bool
    }

    final class State {
        var ctm: CGAffineTransform = .identity
        var stack: [CGAffineTransform] = []
        var rects: [CGRect] = []
        var depth = 0
        var lastInlineCTM: CGAffineTransform?
    }

    public static func scan(_ page: CGPDFPage) -> Result {
        let state = State()
        let stream = CGPDFContentStreamCreateWithPage(page)
        run(stream, state: state)
        let media = page.getBoxRect(.cropBox)
        let area = media.width * media.height
        let scanned = state.rects.contains { r in
            let i = r.intersection(media)
            return !i.isNull && area > 0 && (i.width * i.height) / area >= 0.85
        }
        return Result(rects: state.rects, isScanned: scanned)
    }

    static func run(_ stream: CGPDFContentStreamRef, state: State) {
        guard let table = CGPDFOperatorTableCreate() else { return }
        CGPDFOperatorTableSetCallback(table, "q") { scanner, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            s.stack.append(s.ctm)
            _ = scanner
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            if let t = s.stack.popLast() { s.ctm = t }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            var v = [CGPDFReal](repeating: 0, count: 6)
            for i in (0..<6).reversed() {
                guard CGPDFScannerPopNumber(scanner, &v[i]) else { return }
            }
            let m = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
            s.ctm = m.concatenating(s.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            var namePtr: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &namePtr), let namePtr else { return }
            let cs = CGPDFScannerGetContentStream(scanner)
            guard let obj = CGPDFContentStreamGetResource(cs, "XObject", namePtr) else { return }
            var xstream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(obj, .stream, &xstream), let xstream, let dict = CGPDFStreamGetDictionary(xstream) else { return }
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype else { return }
            let kind = String(cString: subtype)
            if kind == "Image" {
                s.rects.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(s.ctm))
            } else if kind == "Form", s.depth < 8 {
                // Forms carry their own /Matrix and resources; images inside them count too.
                var matrix = CGAffineTransform.identity
                var arr: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(dict, "Matrix", &arr), let arr, CGPDFArrayGetCount(arr) == 6 {
                    var v = [CGPDFReal](repeating: 0, count: 6)
                    for i in 0..<6 { CGPDFArrayGetNumber(arr, i, &v[i]) }
                    matrix = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
                }
                var res: CGPDFDictionaryRef?
                CGPDFDictionaryGetDictionary(dict, "Resources", &res)
                let saved = s.ctm, savedStack = s.stack
                s.ctm = matrix.concatenating(s.ctm)
                s.depth += 1
                let inner = CGPDFContentStreamCreateWithStream(xstream, res ?? dict, cs)
                ImageRegions.run(inner, state: s)
                s.depth -= 1
                s.ctm = saved; s.stack = savedStack
            }
        }
        // Inline images: the scanner consumes BI…ID…EI as one unit and reports
        // it through the "EI" operator (and on some systems "BI"); record once.
        let inline: CGPDFOperatorCallback = { _, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            if s.lastInlineCTM == s.ctm, let last = s.rects.last, last == CGRect(x: 0, y: 0, width: 1, height: 1).applying(s.ctm) { return }
            s.lastInlineCTM = s.ctm
            s.rects.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(s.ctm))
        }
        CGPDFOperatorTableSetCallback(table, "BI", inline)
        CGPDFOperatorTableSetCallback(table, "EI", inline)
        // Any other painting operator resets inline-image de-duplication.
        let reset: CGPDFOperatorCallback = { _, info in
            Unmanaged<State>.fromOpaque(info!).takeUnretainedValue().lastInlineCTM = nil
        }
        for op in ["Tj", "TJ", "f", "S", "B", "re"] { CGPDFOperatorTableSetCallback(table, op, reset) }

        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFOperatorTableRelease(table)
    }
}
