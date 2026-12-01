import AppKit
import EditorCore
import Testing
@testable import MarkdownRender

@Suite struct MarkdownRenderTests {
    static let fixture = """
    # Title

    Some *emphasis*, **strong**, ~~gone~~ and `code` with a [link](https://example.com).

    ## Lists

    - one
    - two
      - nested
    1. first
    2. second

    - [x] done
    - [ ] todo

    > quoted text

    ```swift
    let x = 42
    ```

    | Name | Value |
    |------|-------|
    | a    | 1     |

    ---

    ![pic](pixel.png)
    """

    func render(base: URL? = nil) -> NSAttributedString {
        MarkdownRenderer(style: .plain, baseURL: base).render(Self.fixture)
    }

    func attrs(of needle: String, in s: NSAttributedString) throws -> [NSAttributedString.Key: Any] {
        let r = (s.string as NSString).range(of: needle)
        try #require(r.location != NSNotFound, "missing \(needle)")
        return s.attributes(at: r.location, effectiveRange: nil)
    }

    @Test func headingsAreLargerAndTagged() throws {
        let s = render()
        let h1 = try attrs(of: "Title", in: s)
        let body = try attrs(of: "Some", in: s)
        #expect((h1[.font] as! NSFont).pointSize > (body[.font] as! NSFont).pointSize)
        #expect(h1[.kaimaraBlock] as? String == "h1")
        #expect(try attrs(of: "Lists", in: s)[.kaimaraBlock] as? String == "h2")
        #expect(!s.string.contains("#"), "markers are not shown")
    }

    @Test func inlineStyles() throws {
        let s = render()
        let em = try attrs(of: "emphasis", in: s)[.font] as! NSFont
        #expect(em.fontDescriptor.symbolicTraits.contains(.italic))
        let strong = try attrs(of: "strong", in: s)[.font] as! NSFont
        #expect(strong.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(try attrs(of: "gone", in: s)[.strikethroughStyle] != nil)
        let code = try attrs(of: "code", in: s)[.font] as! NSFont
        #expect(code.isFixedPitch)
        #expect(try attrs(of: "link", in: s)[.link] as? URL == URL(string: "https://example.com"))
    }

    @Test func listsAndTasks() throws {
        let s = render()
        #expect(s.string.contains("•\tone"))
        #expect(s.string.contains("◦\tnested"))
        #expect(s.string.contains("1.\tfirst"))
        #expect(s.string.contains("2.\tsecond"))
        #expect(try attrs(of: "☑", in: s)[.kaimaraTask] as? Bool == true)
        #expect(try attrs(of: "☐", in: s)[.kaimaraTask] as? Bool == false)
    }

    @Test func codeBlockIsHighlighted() throws {
        let s = render()
        let kw = try attrs(of: "let", in: s)
        #expect(kw[.kaimaraBlock] as? String == "code")
        #expect((kw[.font] as! NSFont).isFixedPitch)
        #expect(kw[.foregroundColor] as? NSColor == .systemPurple, "keyword coloured by the syntax palette")
    }

    @Test func quoteTableRuleImage() throws {
        let s = render()
        #expect(try attrs(of: "quoted text", in: s)[.foregroundColor] as? NSColor == NSColor.secondaryLabelColor)
        #expect(try attrs(of: "Name", in: s)[.kaimaraBlock] as? String == "th")
        #expect(s.string.contains("\na\t1"), "one line per row, cells separated by tabs")
        let p = try attrs(of: "Name", in: s)[.paragraphStyle] as! NSParagraphStyle
        #expect(p.tabStops.count == 1 && p.tabStops[0].location > ("Name" as NSString).size().width)
        #expect(s.string.contains("· · ·"))
        #expect(s.string.contains("[image: pic]"), "missing image falls back to its alt text")
    }

    @Test func relativeImageLoadsFromBaseURL() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let img = NSImage(size: NSSize(width: 4, height: 4))
        img.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 4, height: 4).fill(); img.unlockFocus()
        let png = NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        try png.write(to: dir.appendingPathComponent("pixel.png"))
        let s = render(base: dir)
        var found = false
        s.enumerateAttribute(.attachment, in: NSRange(location: 0, length: s.length)) { v, _, _ in if v != nil { found = true } }
        #expect(found)
    }

    @Test func fenceLanguages() {
        #expect(MarkdownRenderer.language(forFence: "python") == .python)
        #expect(MarkdownRenderer.language(forFence: "ts title=x") == .typescript)
        #expect(MarkdownRenderer.language(forFence: "mermaid") == .plainText)
    }

    @Test func sourceTokens() {
        let src = "# Head\n\nSome *em* and `code` [l](u)\n"
        let toks = MarkdownSourceTokens.tokens(in: src)
        let ns = src as NSString
        func text(_ k: TokenKind) -> [String] { toks.filter { $0.kind == k }.map { ns.substring(with: $0.range) } }
        #expect(text(.keyword) == ["# Head"])
        #expect(text(.type) == ["*em*"])
        #expect(text(.string) == ["`code`"])
        #expect(text(.function) == ["[l](u)"])
    }
}
