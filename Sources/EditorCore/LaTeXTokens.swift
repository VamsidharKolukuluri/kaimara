import Foundation

/// Syntax colours for LaTeX source, from a light scan of the lines in view
/// (no grammar needed): comments, commands, environment names in
/// \begin/\end, inline and display math, and numbers with units.
public enum LaTeXTokens {
    /// Tokens in `range` of `text` (whole lines are scanned).
    public static func tokens(in text: NSString, range: NSRange) -> [HighlightToken] {
        var out: [HighlightToken] = []
        let lines = text.lineRange(for: range)
        let s = text.substring(with: lines) as NSString
        let base = lines.location
        func add(_ r: NSRange, _ kind: TokenKind) { if r.length > 0 { out.append(HighlightToken(range: NSRange(location: base + r.location, length: r.length), kind: kind)) } }

        var i = 0
        let n = s.length
        var mathStart: Int?          // inside $...$ or \( \) on this line
        func ch(_ k: Int) -> unichar { k < n ? s.character(at: k) : 0 }
        let backslash: unichar = 0x5C, percent: unichar = 0x25, dollar: unichar = 0x24, newline: unichar = 0x0A
        func isLetter(_ c: unichar) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x40 }
        while i < n {
            let c = ch(i)
            if c == newline { if let m = mathStart { add(NSRange(location: m, length: i - m), .string); mathStart = nil }; i += 1; continue }
            if c == percent {   // comment to end of line
                var e = i
                while e < n, ch(e) != newline { e += 1 }
                if let m = mathStart { add(NSRange(location: m, length: i - m), .string); mathStart = nil }
                add(NSRange(location: i, length: e - i), .comment)
                i = e; continue
            }
            if c == dollar {
                let len = ch(i + 1) == dollar ? 2 : 1
                if let m = mathStart { add(NSRange(location: m, length: i + len - m), .string); mathStart = nil }
                else { mathStart = i }
                i += len; continue
            }
            if c == backslash {
                var e = i + 1
                if isLetter(ch(e)) { while isLetter(ch(e)) { e += 1 } } else if e < n { e += 1 }
                let name = s.substring(with: NSRange(location: i + 1, length: e - i - 1))
                if name == "(" || name == "[" { if mathStart == nil { mathStart = i }; i = e; continue }
                if name == ")" || name == "]" { if let m = mathStart { add(NSRange(location: m, length: e - m), .string); mathStart = nil }; i = e; continue }
                if mathStart == nil {
                    let kind: TokenKind = ["begin", "end", "documentclass", "usepackage", "section", "subsection", "subsubsection",
                                           "chapter", "part", "paragraph", "input", "include", "newcommand", "renewcommand",
                                           "def", "label", "ref", "cite", "item"].contains(name) ? .keyword : .function
                    add(NSRange(location: i, length: e - i), kind)
                    // \begin{name} / \end{name}: the environment name.
                    if (name == "begin" || name == "end"), ch(e) == 0x7B {
                        var f = e + 1
                        while f < n, ch(f) != 0x7D, ch(f) != newline { f += 1 }
                        add(NSRange(location: e + 1, length: f - e - 1), .type)
                        i = f; continue
                    }
                }
                i = e; continue
            }
            if mathStart == nil, (0x30...0x39).contains(c), i == 0 || !isLetter(ch(i - 1)) {
                var e = i
                while e < n, (0x30...0x39).contains(ch(e)) || ch(e) == 0x2E { e += 1 }
                for unit in ["pt", "em", "ex", "cm", "mm", "in", "bp", "sp"] where s.length >= e + 2 && s.substring(with: NSRange(location: e, length: 2)) == unit { e += 2; break }
                add(NSRange(location: i, length: e - i), .number)
                i = e; continue
            }
            i += 1
        }
        if let m = mathStart { add(NSRange(location: m, length: n - m), .string) }
        return out
    }
}
