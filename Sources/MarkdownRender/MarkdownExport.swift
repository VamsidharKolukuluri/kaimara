import AppKit
import Markdown

/// Exports a Markdown document: to PDF (the same rendering as the preview,
/// on white pages, paginated by AppKit's printing) or to a standalone HTML
/// file with a small built-in stylesheet.
public enum MarkdownExport {
    public struct PageSetup: Sendable {
        public var paper: NSSize
        public var margin: CGFloat
        public init(paper: NSSize, margin: CGFloat = 56) { self.paper = paper; self.margin = margin }
        public static let a4 = PageSetup(paper: NSSize(width: 595, height: 842))
        public static let letter = PageSetup(paper: NSSize(width: 612, height: 792))
        /// Letter in the US and Canada, A4 elsewhere.
        public static var local: PageSetup {
            let r = Locale.current.region?.identifier ?? ""
            return ["US", "CA", "MX", "PH"].contains(r) ? .letter : .a4
        }
    }

    public enum ExportError: Error, CustomStringConvertible {
        case printFailed
        public var description: String { "The PDF could not be written." }
    }

    /// Writes `rendered` to a paginated PDF at `url`. Main thread only (AppKit printing).
    @MainActor
    public static func pdf(_ rendered: NSAttributedString, to url: URL, page: PageSetup = .local) throws {
        let width = page.paper.width - 2 * page.margin
        let storage = NSTextStorage(attributedString: rendered)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100), textContainer: container)
        tv.drawsBackground = false
        tv.isVerticallyResizable = true
        tv.textContainerInset = .zero
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        tv.setFrameSize(NSSize(width: width, height: ceil(used.height) + 4))

        let info = NSPrintInfo()
        info.paperSize = page.paper
        info.topMargin = page.margin; info.bottomMargin = page.margin
        info.leftMargin = page.margin; info.rightMargin = page.margin
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        try? FileManager.default.removeItem(at: url)
        let op = NSPrintOperation(view: tv, printInfo: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        guard op.run(), FileManager.default.fileExists(atPath: url.path) else { throw ExportError.printFailed }
    }

    /// A standalone HTML page for `source`, titled from its first heading.
    public static func html(_ source: String, title fallback: String) -> String {
        let doc = Document(parsing: source)
        let body = HTMLFormatter.format(doc)
        var title = fallback
        for child in doc.children {
            if let h = child as? Heading { title = h.plainText; break }
        }
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title>
        <style>
        :root { color-scheme: light dark; --fg: #2b2a27; --dim: #6f6b63; --bg: #fdfcf9; --code: #f2efe8; --rule: #e4e0d6; --accent: #3d7a6e; }
        @media (prefers-color-scheme: dark) { :root { --fg: #e6e3dc; --dim: #9a958b; --bg: #1d2027; --code: #262a33; --rule: #343843; --accent: #8cc7b8; } }
        body { margin: 0; background: var(--bg); color: var(--fg); font: 16px/1.65 -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; }
        main { max-width: 46rem; margin: 0 auto; padding: 3rem 1.5rem 5rem; }
        h1, h2, h3, h4 { line-height: 1.25; margin: 2em 0 .6em; } h1 { font-size: 2em; margin-top: 0; } h2 { font-size: 1.5em; }
        a { color: var(--accent); } img { max-width: 100%; }
        code, pre { font: .9em ui-monospace, SFMono-Regular, Menlo, monospace; background: var(--code); border-radius: 5px; }
        code { padding: .15em .35em; } pre { padding: 1em 1.2em; overflow-x: auto; } pre code { padding: 0; background: none; }
        blockquote { margin: 1em 0; padding: 0 1em; color: var(--dim); border-left: 3px solid var(--rule); }
        table { border-collapse: collapse; } th, td { border: 1px solid var(--rule); padding: .4em .8em; } hr { border: 0; border-top: 1px solid var(--rule); }
        li > input[type=checkbox] { margin-right: .4em; }
        </style>
        </head>
        <body><main>
        \(body)
        </main></body>
        </html>

        """
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
