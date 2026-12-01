import AppKit
import EditorCore
import Markdown

/// Colours and sizes for the preview, supplied by the app's theme.
public struct MarkdownStyle {
    public var text: NSColor
    public var secondary: NSColor
    public var accent: NSColor
    public var codeBackground: NSColor
    public var bodySize: CGFloat
    public var syntax: (TokenKind) -> NSColor

    public init(text: NSColor, secondary: NSColor, accent: NSColor, codeBackground: NSColor, bodySize: CGFloat = 14.5,
                syntax: @escaping (TokenKind) -> NSColor) {
        self.text = text; self.secondary = secondary; self.accent = accent
        self.codeBackground = codeBackground; self.bodySize = bodySize; self.syntax = syntax
    }

    nonisolated(unsafe) public static let plain = MarkdownStyle(text: .textColor, secondary: .secondaryLabelColor, accent: .linkColor,
                                            codeBackground: NSColor.gray.withAlphaComponent(0.1)) { _ in .systemPurple }
}

/// Custom attribute marking a task-list checkbox (value: Bool, checked).
public extension NSAttributedString.Key {
    static let kaimaraTask = NSAttributedString.Key("kaimara.task")
    static let kaimaraBlock = NSAttributedString.Key("kaimara.block")
}

/// Renders Markdown (CommonMark + GFM) to an attributed string for a TextKit
/// text view: no WebView. Pure function of (source, style, base URL), so it
/// can run off the main thread.
public struct MarkdownRenderer {
    public var style: MarkdownStyle
    public var baseURL: URL?
    public var maxImageWidth: CGFloat = 640

    public init(style: MarkdownStyle, baseURL: URL? = nil) {
        self.style = style
        self.baseURL = baseURL
    }

    public func render(_ source: String) -> NSAttributedString {
        let doc = Document(parsing: source, options: [.parseBlockDirectives])
        let out = NSMutableAttributedString()
        for (i, block) in doc.blockChildren.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n")) }
            renderBlock(block, into: out, context: Context())
        }
        return out
    }

    // MARK: Fonts and paragraphs

    struct Context {
        var indent: CGFloat = 0
        var quote = false
        var listDepth = 0
    }

    var bodyFont: NSFont { NSFont.systemFont(ofSize: style.bodySize) }
    var codeFont: NSFont { NSFont.monospacedSystemFont(ofSize: style.bodySize - 1.5, weight: .regular) }

    func headingFont(_ level: Int) -> NSFont {
        let sizes: [CGFloat] = [26, 21, 17.5, 15.5, 14.5, 14]
        return NSFont.systemFont(ofSize: sizes[min(max(level, 1), 6) - 1], weight: level <= 2 ? .semibold : .bold)
    }

    func paragraph(_ ctx: Context, before: CGFloat = 0, after: CGFloat = 10, lineHeight: CGFloat = 1.4,
                   firstIndent: CGFloat? = nil) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = lineHeight
        p.paragraphSpacingBefore = before
        p.paragraphSpacing = after
        p.headIndent = ctx.indent
        p.firstLineHeadIndent = firstIndent ?? ctx.indent
        return p
    }

    func baseAttributes(_ ctx: Context) -> [NSAttributedString.Key: Any] {
        [.font: bodyFont, .foregroundColor: ctx.quote ? style.secondary : style.text, .paragraphStyle: paragraph(ctx)]
    }

    // MARK: Blocks

    func renderBlock(_ block: Markup, into out: NSMutableAttributedString, context ctx: Context) {
        switch block {
        case let h as Heading:
            var a = baseAttributes(ctx)
            a[.font] = headingFont(h.level)
            a[.paragraphStyle] = paragraph(ctx, before: h.level <= 2 ? 14 : 8, after: 8, lineHeight: 1.2)
            a[.kaimaraBlock] = "h\(h.level)"
            renderInlines(h.children, into: out, attributes: a)
        case let p as Paragraph:
            var a = baseAttributes(ctx)
            a[.kaimaraBlock] = "p"
            renderInlines(p.children, into: out, attributes: a)
        case let code as CodeBlock:
            renderCode(code, into: out, context: ctx)
        case let q as BlockQuote:
            var inner = ctx
            inner.indent += 18
            inner.quote = true
            renderChildren(q.blockChildren.map { $0 }, into: out, context: inner)
        case let list as UnorderedList:
            renderList(Array(list.listItems), ordered: false, start: 1, into: out, context: ctx)
        case let list as OrderedList:
            renderList(Array(list.listItems), ordered: true, start: Int(list.startIndex), into: out, context: ctx)
        case let table as Markdown.Table:
            renderTable(table, into: out, context: ctx)
        case is ThematicBreak:
            var a = baseAttributes(ctx)
            a[.foregroundColor] = style.secondary.withAlphaComponent(0.5)
            a[.kaimaraBlock] = "hr"
            a[.paragraphStyle] = { let p = NSMutableParagraphStyle(); p.alignment = .center; p.paragraphSpacing = 10; p.paragraphSpacingBefore = 6; return p }()
            out.append(NSAttributedString(string: "· · ·", attributes: a))
        case let html as HTMLBlock:
            var a = baseAttributes(ctx)
            a[.font] = codeFont
            a[.foregroundColor] = style.secondary
            out.append(NSAttributedString(string: html.rawHTML.trimmingCharacters(in: .newlines), attributes: a))
        default:
            renderChildren(block.children.compactMap { $0 as? BlockMarkup }, into: out, context: ctx)
        }
    }

    func renderChildren(_ blocks: [Markup], into out: NSMutableAttributedString, context ctx: Context) {
        for (i, b) in blocks.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n")) }
            renderBlock(b, into: out, context: ctx)
        }
    }

    func renderList(_ items: [ListItem], ordered: Bool, start: Int, into out: NSMutableAttributedString, context ctx: Context) {
        for (i, item) in items.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n")) }
            var inner = ctx
            inner.indent += 22
            inner.listDepth += 1
            let marker: String
            var a = baseAttributes(ctx)
            if let checkbox = item.checkbox {
                marker = checkbox == .checked ? "☑\t" : "☐\t"
                a[.kaimaraTask] = checkbox == .checked
            } else {
                marker = ordered ? "\(start + i).\t" : (ctx.listDepth % 2 == 0 ? "•\t" : "◦\t")
            }
            a[.foregroundColor] = style.secondary
            let p = paragraph(inner, after: 4, firstIndent: ctx.indent + 4)
            (p as! NSMutableParagraphStyle).tabStops = [NSTextTab(textAlignment: .left, location: inner.indent)]
            a[.paragraphStyle] = p
            out.append(NSAttributedString(string: marker, attributes: a))
            // The first paragraph shares the marker's line.
            let blocks = Array(item.blockChildren)
            for (j, b) in blocks.enumerated() {
                if j > 0 { out.append(NSAttributedString(string: "\n")) }
                let mark = out.length
                renderBlock(b, into: out, context: inner)
                if j == 0 && !(b is ListItemContainer) {
                    out.addAttribute(.paragraphStyle, value: p, range: NSRange(location: mark, length: out.length - mark))
                }
            }
        }
    }

    func renderCode(_ code: CodeBlock, into out: NSMutableAttributedString, context ctx: Context) {
        var text = code.code
        if text.hasSuffix("\n") { text.removeLast() }
        let p = paragraph(ctx, before: 4, after: 12, lineHeight: 1.3)
        (p as! NSMutableParagraphStyle).headIndent = ctx.indent + 12
        (p as! NSMutableParagraphStyle).firstLineHeadIndent = ctx.indent + 12
        let a: [NSAttributedString.Key: Any] = [.font: codeFont, .foregroundColor: style.text, .backgroundColor: style.codeBackground,
                                               .paragraphStyle: p, .kaimaraBlock: "code"]
        let start = out.length
        out.append(NSAttributedString(string: text, attributes: a))
        let lang = Self.language(forFence: code.language ?? "")
        guard lang != .plainText else { return }
        for t in SyntaxHighlighter.shared.highlight(text, language: lang) {
            out.addAttribute(.foregroundColor, value: style.syntax(t.kind), range: NSRange(location: start + t.range.location, length: t.range.length))
        }
    }

    public static func language(forFence info: String) -> SourceLanguage {
        let word = info.split(separator: " ").first.map { String($0).lowercased() } ?? ""
        let aliases = ["py": "py", "python": "py", "js": "js", "javascript": "js", "jsx": "js", "ts": "ts", "typescript": "ts",
                       "tsx": "tsx", "json": "json", "c": "c", "h": "c", "go": "go", "golang": "go", "rust": "rs", "rs": "rs", "swift": "swift"]
        guard let ext = aliases[word] else { return .plainText }
        return SourceLanguage.detect(fileName: "x." + ext)
    }

    func renderTable(_ table: Markdown.Table, into out: NSMutableAttributedString, context ctx: Context) {
        let head = Array(table.head.cells).map { $0.plainText }
        let rows = table.body.rows.map { Array($0.cells).map(\.plainText) }
        let all = [head] + rows
        let columns = all.map(\.count).max() ?? 0
        let font = bodyFont
        let bold = NSFont.systemFont(ofSize: style.bodySize, weight: .semibold)
        // Tab stops at each column's widest cell.
        var stops: [NSTextTab] = []
        var x = ctx.indent
        // The first column starts at the indent; each later column gets a stop
        // just past the widest cell before it.
        for c in 0..<columns {
            let w = all.map { c < $0.count ? ($0[c] as NSString).size(withAttributes: [.font: bold]).width : 0 }.max() ?? 0
            x += w + 28
            if c < columns - 1 { stops.append(NSTextTab(textAlignment: .left, location: x)) }
        }
        for (r, row) in all.enumerated() {
            if r > 0 { out.append(NSAttributedString(string: "\n")) }
            let p = paragraph(ctx, after: r == all.count - 1 ? 10 : 3, lineHeight: 1.3)
            (p as! NSMutableParagraphStyle).tabStops = stops
            let a: [NSAttributedString.Key: Any] = [.font: r == 0 ? bold : font, .foregroundColor: style.text, .paragraphStyle: p, .kaimaraBlock: r == 0 ? "th" : "td"]
            out.append(NSAttributedString(string: row.joined(separator: "\t"), attributes: a))
        }
    }

    // MARK: Inlines

    func renderInlines(_ children: some Sequence<Markup>, into out: NSMutableAttributedString, attributes a: [NSAttributedString.Key: Any]) {
        for child in children { renderInline(child, into: out, attributes: a) }
    }

    func withTrait(_ a: [NSAttributedString.Key: Any], _ trait: NSFontDescriptor.SymbolicTraits) -> [NSAttributedString.Key: Any] {
        var a = a
        let f = a[.font] as? NSFont ?? bodyFont
        let d = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(trait))
        a[.font] = NSFont(descriptor: d, size: f.pointSize) ?? f
        return a
    }

    func renderInline(_ node: Markup, into out: NSMutableAttributedString, attributes a: [NSAttributedString.Key: Any]) {
        switch node {
        case let t as Markdown.Text:
            out.append(NSAttributedString(string: t.string, attributes: a))
        case is SoftBreak:
            out.append(NSAttributedString(string: " ", attributes: a))
        case is LineBreak:
            out.append(NSAttributedString(string: "\u{2028}", attributes: a))
        case let e as Emphasis:
            renderInlines(e.children, into: out, attributes: withTrait(a, .italic))
        case let s as Strong:
            renderInlines(s.children, into: out, attributes: withTrait(a, .bold))
        case let s as Strikethrough:
            var b = a
            b[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            renderInlines(s.children, into: out, attributes: b)
        case let c as InlineCode:
            var b = a
            b[.font] = codeFont
            b[.backgroundColor] = style.codeBackground
            out.append(NSAttributedString(string: c.code, attributes: b))
        case let l as Markdown.Link:
            var b = a
            b[.foregroundColor] = style.accent
            if let dest = l.destination, let url = resolve(dest) { b[.link] = url }
            renderInlines(l.children, into: out, attributes: b)
        case let img as Markdown.Image:
            if let src = img.source, let url = resolve(src), url.isFileURL, let image = NSImage(contentsOf: url) {
                let attachment = NSTextAttachment()
                let size = image.size
                let scale = size.width > maxImageWidth ? maxImageWidth / size.width : 1
                attachment.image = image
                attachment.bounds = CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
                let s = NSMutableAttributedString(attachment: attachment)
                s.addAttributes(a, range: NSRange(location: 0, length: s.length))
                out.append(s)
            } else {
                var b = a
                b[.foregroundColor] = style.secondary
                out.append(NSAttributedString(string: "[image: \(img.plainText.isEmpty ? (img.source ?? "") : img.plainText)]", attributes: b))
            }
        case let html as InlineHTML:
            var b = a
            b[.foregroundColor] = style.secondary
            out.append(NSAttributedString(string: html.rawHTML, attributes: b))
        default:
            renderInlines(node.children, into: out, attributes: a)
        }
    }

    func resolve(_ dest: String) -> URL? {
        if let u = URL(string: dest), u.scheme != nil { return u }
        guard let baseURL else { return URL(string: dest) }
        let path = dest.removingPercentEncoding ?? dest
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : baseURL.appendingPathComponent(path).standardizedFileURL
    }
}
