import EditorCore
import Foundation
import Markdown

/// Syntax tokens for Markdown *source* in the editor, derived from the same
/// swift-markdown parse as the preview (headings, emphasis, code, links, quotes).
public enum MarkdownSourceTokens {
    public static func tokens(in text: String) -> [HighlightToken] {
        let doc = Document(parsing: text)
        let lines = LineIndex(text)
        let ns = text as NSString
        var out: [HighlightToken] = []

        /// swift-markdown columns are 1-based UTF-8 offsets within a line.
        func offset(_ loc: SourceLocation) -> Int? {
            guard let lineRange = lines.range(ofLine: loc.line) else { return nil }
            let line = ns.substring(with: lineRange)
            let utf8 = Array(line.utf8)
            let n = min(max(loc.column - 1, 0), utf8.count)
            let prefix = String(decoding: utf8[0..<n], as: UTF8.self)
            return lineRange.location + (prefix as NSString).length
        }

        func add(_ node: Markup, _ kind: TokenKind) {
            guard let r = node.range, let a = offset(r.lowerBound), let b = offset(r.upperBound), b > a else { return }
            out.append(HighlightToken(range: NSRange(location: a, length: b - a), kind: kind))
        }

        func walk(_ node: Markup) {
            switch node {
            case is Heading: add(node, .keyword)
            case is BlockQuote: add(node, .comment)
            case is CodeBlock, is InlineCode: add(node, .string); return
            case is Emphasis, is Strong: add(node, .type)
            case is Markdown.Link, is Markdown.Image: add(node, .function); return
            case is ThematicBreak: add(node, .comment)
            case is HTMLBlock, is InlineHTML: add(node, .attribute)
            default: break
            }
            for c in node.children { walk(c) }
        }
        walk(doc)
        return out
    }
}
