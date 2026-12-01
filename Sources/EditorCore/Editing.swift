import Foundation

/// One replacement in the text, and the selection to leave afterwards.
public struct TextChange: Equatable, Sendable {
    public let range: NSRange
    public let text: String
    public let selection: NSRange
    public init(range: NSRange, text: String, selection: NSRange) { self.range = range; self.text = text; self.selection = selection }
}

/// Everyday code-editing commands, as pure functions of the text and the
/// selection: the editor applies the returned change as one undo step.
public enum Editing {
    // MARK: Lines

    /// The range of the whole lines the selection touches (a selection that
    /// ends at the very start of a line does not include that line).
    public static func lineRange(_ text: NSString, _ selection: NSRange) -> NSRange {
        var sel = selection
        if sel.length > 0, NSMaxRange(sel) <= text.length, NSMaxRange(sel) > 0,
           text.character(at: NSMaxRange(sel) - 1) == 10 { sel.length -= 1 }
        return text.lineRange(for: sel)
    }

    private static func lines(_ text: NSString, _ range: NSRange) -> (lines: [String], endsWithNewline: Bool) {
        var body = text.substring(with: range)
        let ends = body.hasSuffix("\n")
        if ends { body.removeLast() }
        return (body.components(separatedBy: "\n"), ends)
    }

    private static func indentation(of line: String) -> String { String(line.prefix { $0 == " " || $0 == "\t" }) }

    /// The file's own indent step: a tab if lines start with tabs, else the
    /// smallest space indent in use (2 or 4, or 8), else four spaces.
    public static func indentUnit(of text: String) -> String {
        var smallest = Int.max
        var seen = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).prefix(400) {
            if line.first == "\t" { return "\t" }
            let n = line.prefix { $0 == " " }.count
            if n >= 2, n < line.count { smallest = min(smallest, n); seen += 1 }
        }
        if seen == 0 { return "    " }
        return String(repeating: " ", count: smallest >= 8 ? 8 : smallest >= 4 ? 4 : smallest == 3 ? 3 : 2)
    }

    // MARK: Comments

    /// The line-comment marker of a language, if it has one.
    public static func commentToken(for language: SourceLanguage) -> String? {
        switch language {
        case .swift, .javascript, .typescript, .tsx, .c, .cpp, .java, .go, .rust: "//"
        case .python, .ruby, .shell: "#"
        case .latex: "%"
        case .lua: "--"
        case .json, .plainText: nil
        }
    }

    /// ⌘/: comments the selected lines, or uncomments them when every one
    /// (that has text) is already a comment. The marker goes at the lines'
    /// common indentation, so the block stays aligned.
    public static func toggleComment(_ text: NSString, selection: NSRange, token: String) -> TextChange {
        let range = lineRange(text, selection)
        let (all, ends) = lines(text, range)
        let content = all.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let commented = !content.isEmpty && content.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix(token) }
        let common = content.map { indentation(of: $0).count }.min() ?? 0
        var firstDelta = 0, total = 0
        let out = all.enumerated().map { i, line -> String in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
            var new: String
            if commented {
                let indent = indentation(of: line)
                var rest = String(line.dropFirst(indent.count).dropFirst(token.count))
                if rest.hasPrefix(" ") { rest.removeFirst() }
                new = indent + rest
            } else {
                let at = line.index(line.startIndex, offsetBy: common)
                new = String(line[..<at]) + token + " " + String(line[at...])
            }
            let delta = (new as NSString).length - (line as NSString).length
            if i == 0 { firstDelta = delta }
            total += delta
            return new
        }
        let replacement = out.joined(separator: "\n") + (ends ? "\n" : "")
        return TextChange(range: range, text: replacement, selection: shifted(selection, lineStart: range.location, firstDelta: firstDelta, total: total, text: text))
    }

    /// The selection after its lines grew or shrank: the caret keeps its place in the text.
    private static func shifted(_ selection: NSRange, lineStart: Int, firstDelta: Int, total: Int, text: NSString) -> NSRange {
        if selection.length == 0 {
            return NSRange(location: max(lineStart, selection.location + firstDelta), length: 0)
        }
        let start = max(lineStart, selection.location + (selection.location > lineStart ? firstDelta : 0))
        let end = max(start, NSMaxRange(selection) + total)
        return NSRange(location: start, length: end - start)
    }

    // MARK: Indent

    /// Tab with a selection across lines: indents them one step.
    public static func indent(_ text: NSString, selection: NSRange, unit: String) -> TextChange {
        let range = lineRange(text, selection)
        let (all, ends) = lines(text, range)
        var firstDelta = 0, total = 0
        let n = (unit as NSString).length
        let out = all.enumerated().map { i, line -> String in
            guard !line.isEmpty else { return line }
            if i == 0 { firstDelta = n }
            total += n
            return unit + line
        }
        return TextChange(range: range, text: out.joined(separator: "\n") + (ends ? "\n" : ""),
                          selection: shifted(selection, lineStart: range.location, firstDelta: firstDelta, total: total, text: text))
    }

    /// ⇧Tab: removes one step of indentation from the selected lines; nil when none has any.
    public static func outdent(_ text: NSString, selection: NSRange, unit: String) -> TextChange? {
        let range = lineRange(text, selection)
        let (all, ends) = lines(text, range)
        var firstDelta = 0, total = 0
        let width = unit == "\t" ? 4 : unit.count
        let out = all.enumerated().map { i, line -> String in
            var removed = 0
            if line.hasPrefix("\t") { removed = 1 } else { removed = min(width, line.prefix { $0 == " " }.count) }
            if i == 0 { firstDelta = -removed }
            total -= removed
            return String(line.dropFirst(removed))
        }
        guard total != 0 else { return nil }
        return TextChange(range: range, text: out.joined(separator: "\n") + (ends ? "\n" : ""),
                          selection: shifted(selection, lineStart: range.location, firstDelta: firstDelta, total: total, text: text))
    }

    // MARK: Moving and copying lines

    /// ⌥↑ / ⌥↓: moves the selected lines past their neighbour; nil at the edge of the file.
    public static func moveLines(_ text: NSString, selection: NSRange, up: Bool) -> TextChange? {
        let range = lineRange(text, selection)
        if up {
            guard range.location > 0 else { return nil }
            let above = text.lineRange(for: NSRange(location: range.location - 1, length: 0))
            var moving = text.substring(with: range), other = text.substring(with: above)
            // The last line of the file has no newline of its own: hand it over.
            if !moving.hasSuffix("\n") { moving += "\n"; other.removeLast() }
            return TextChange(range: NSUnionRange(above, range), text: moving + other,
                              selection: NSRange(location: selection.location - above.length, length: selection.length))
        }
        guard NSMaxRange(range) < text.length else { return nil }
        let below = text.lineRange(for: NSRange(location: NSMaxRange(range), length: 0))
        var moving = text.substring(with: range), other = text.substring(with: below)
        if !other.hasSuffix("\n") { other += "\n"; moving.removeLast() }
        return TextChange(range: NSUnionRange(range, below), text: other + moving,
                          selection: NSRange(location: selection.location + (other as NSString).length, length: selection.length))
    }

    /// ⇧⌘D: repeats the selected lines below themselves, with the selection on the copy.
    public static func duplicateLines(_ text: NSString, selection: NSRange) -> TextChange {
        let range = lineRange(text, selection)
        let body = text.substring(with: range)
        let insert = body.hasSuffix("\n") ? body : "\n" + body
        let offset = body.hasSuffix("\n") ? range.length : range.length + 1
        return TextChange(range: NSRange(location: NSMaxRange(range), length: 0), text: insert,
                          selection: NSRange(location: selection.location + offset, length: selection.length))
    }

    // MARK: Newlines

    /// What Return inserts at `location`: a newline and the line's indentation,
    /// one step deeper after an opener (`{`, `[`, `(`, or `:` in Python). Between
    /// a pair (`{|}`) the closer goes on its own line and `caretOffset` is where
    /// the caret belongs within the inserted text.
    public static func newline(_ text: NSString, at location: Int, unit: String, language: SourceLanguage) -> (text: String, caretOffset: Int) {
        let line = text.lineRange(for: NSRange(location: location, length: 0))
        let before = text.substring(with: NSRange(location: line.location, length: location - line.location))
        let indent = indentation(of: before)
        let trimmed = before.trimmingCharacters(in: .whitespaces)
        let last = trimmed.last
        let next: Character? = location < text.length ? Character(UnicodeScalar(text.character(at: location)) ?? " ") : nil
        let opens = last == "{" || last == "[" || last == "(" || ((language == .python) && last == ":")
        guard opens else { return ("\n" + indent, 1 + (indent as NSString).length) }
        let inner = "\n" + indent + unit
        let closer: Character? = last == "{" ? "}" : last == "[" ? "]" : last == "(" ? ")" : nil
        if let closer, next == closer {
            return (inner + "\n" + indent, (inner as NSString).length)
        }
        return (inner, (inner as NSString).length)
    }

    // MARK: Pairs

    public enum PairAction: Equatable, Sendable {
        /// Insert `text` and put the caret `caretOffset` characters into it.
        case insert(text: String, caretOffset: Int)
        /// The closer is already there: step over it.
        case skip
        /// Put the pair around the selection.
        case wrap(open: String, close: String)
    }

    private static let pairs: [Character: Character] = ["(": ")", "[": "]", "{": "}", "\"": "\"", "'": "'", "`": "`"]
    private static let closers: Set<Character> = [")", "]", "}", "\"", "'", "`"]

    /// What typing `typed` should do beyond inserting it; nil for plain typing.
    public static func pair(typing typed: Character, in text: NSString, selection: NSRange, language: SourceLanguage) -> PairAction? {
        guard language != .plainText else { return nil }
        func char(_ i: Int) -> Character? { i >= 0 && i < text.length ? UnicodeScalar(text.character(at: i)).map(Character.init) : nil }
        let next = char(NSMaxRange(selection)), previous = char(selection.location - 1)
        if selection.length > 0 {
            guard let close = pairs[typed] else { return nil }
            return .wrap(open: String(typed), close: String(close))
        }
        // Typing a closer that is already next: move past it.
        if closers.contains(typed), next == typed {
            // …unless this is a quote starting right after a word character (it opens nothing: an apostrophe).
            return .skip
        }
        guard let close = pairs[typed] else { return nil }
        let isQuote = typed == close
        if isQuote {
            // An apostrophe in a word, or a quote ending a string we are inside of, stays single.
            if let p = previous, p.isLetter || p.isNumber || p == typed || p == "\\" { return nil }
            if typed == "'" && (language == .rust || language == .latex) { return nil }   // lifetimes, prose
            if typed == "`" && !(language == .javascript || language == .typescript || language == .tsx || language == .go || language == .shell || language == .ruby) { return nil }
        }
        // Close only before whitespace, a closer or the end: not in front of existing text.
        if let n = next, !(n.isWhitespace || closers.contains(n) || n == "," || n == ";" || n == ":") { return nil }
        return .insert(text: String(typed) + String(close), caretOffset: 1)
    }

    /// Backspace between an empty pair (`(|)`) removes both: the range to delete, or nil.
    public static func emptyPair(in text: NSString, at location: Int) -> NSRange? {
        guard location > 0, location < text.length,
              let a = UnicodeScalar(text.character(at: location - 1)).map(Character.init),
              let b = UnicodeScalar(text.character(at: location)).map(Character.init),
              pairs[a] == b else { return nil }
        return NSRange(location: location - 1, length: 2)
    }

    // MARK: Matching brackets

    /// The bracket next to the caret and its partner, as two character offsets;
    /// nil when the caret is not beside a bracket or it has no partner nearby.
    /// Looks at most `limit` characters away, and does not read strings or comments.
    public static func matchingBrackets(in text: NSString, at location: Int, limit: Int = 20_000) -> (Int, Int)? {
        let open: [unichar: unichar] = [40: 41, 91: 93, 123: 125]     // ( [ {
        let close: [unichar: unichar] = [41: 40, 93: 91, 125: 123]
        for at in [location - 1, location] where at >= 0 && at < text.length {
            let c = text.character(at: at)
            if let partner = open[c] {
                var depth = 0, i = at
                let end = min(text.length, at + limit)
                while i < end {
                    let x = text.character(at: i)
                    if x == c { depth += 1 } else if x == partner { depth -= 1; if depth == 0 { return (at, i) } }
                    i += 1
                }
            } else if let partner = close[c] {
                var depth = 0, i = at
                let end = max(0, at - limit)
                while i >= end {
                    let x = text.character(at: i)
                    if x == c { depth += 1 } else if x == partner { depth -= 1; if depth == 0 { return (i, at) } }
                    i -= 1
                }
            }
        }
        return nil
    }
}
