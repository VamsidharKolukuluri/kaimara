import Foundation
import Providers

/// The provider-independent part of an inline edit (⌘I in the editor): which
/// lines are edited, what is sent to the model, how its reply is cleaned up,
/// and the line diff shown in the editor while the user decides.
///
/// An inline edit always replaces whole lines. With no selection it targets
/// the caret's line: on a blank line that means "write code here", on a
/// non-blank one "change this line".
public enum InlineEdit {

    // MARK: Target

    /// Expands `selection` (UTF-16) to the whole lines it touches, including
    /// the last line's newline. A selection ending just after a newline does
    /// not pull in the next line.
    public static func targetRange(in text: NSString, selection: NSRange) -> NSRange {
        let len = text.length
        let loc = min(selection.location, len)
        let start = text.lineRange(for: NSRange(location: loc, length: 0)).location
        var end = min(NSMaxRange(selection), len)
        if selection.length > 0, end > start, text.character(at: end - 1) == 0x0A {
            // Already ends at a line boundary.
        } else {
            end = NSMaxRange(text.lineRange(for: NSRange(location: end, length: 0)))
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    // MARK: Prompt

    public struct Context: Sendable, Equatable {
        public var path: String
        public var language: String
        public var before: String
        public var target: String
        public var after: String
        public init(path: String, language: String, before: String, target: String, after: String) {
            self.path = path; self.language = language; self.before = before; self.target = target; self.after = after
        }
    }

    /// Up to `maxBefore` / `maxAfter` characters of surrounding text, cut at line boundaries.
    public static func context(text: NSString, target: NSRange, path: String, language: String,
                               maxBefore: Int = 12_000, maxAfter: Int = 4_000) -> Context {
        var beforeStart = max(0, target.location - maxBefore)
        if beforeStart > 0 {
            // Start at the next full line.
            let line = text.lineRange(for: NSRange(location: beforeStart, length: 0))
            beforeStart = min(NSMaxRange(line), target.location)
        }
        let afterStart = NSMaxRange(target)
        var afterEnd = min(text.length, afterStart + maxAfter)
        if afterEnd < text.length {
            afterEnd = max(afterStart, text.lineRange(for: NSRange(location: afterEnd, length: 0)).location)
        }
        return Context(
            path: path, language: language,
            before: text.substring(with: NSRange(location: beforeStart, length: target.location - beforeStart)),
            target: text.substring(with: target),
            after: text.substring(with: NSRange(location: afterStart, length: afterEnd - afterStart)))
    }

    /// Marks the system prompt, so the offline demo provider can tell an
    /// inline edit from an agent turn.
    public static let marker = "[kaimara-inline-edit]"

    public static let systemPrompt = """
    \(marker)
    You are the inline editing feature of a code editor. The user selected some lines \
    of a file and describes a change. Reply with the complete new text for the selected \
    lines and nothing else: no explanation, no Markdown code fences, no <selection> tags. \
    Your reply replaces the selection exactly, so keep the surrounding indentation style, \
    keep lines you were not asked to change, and do not repeat code from outside the \
    selection. If the selection is an empty line, reply with the code to insert there.
    """

    public static func userPrompt(_ c: Context, instruction: String) -> String {
        func block(_ s: String) -> String { s.isEmpty || s.hasSuffix("\n") ? s : s + "\n" }
        return """
        File: \(c.path) (\(c.language))

        <before>
        \(block(c.before))</before>
        <selection>
        \(block(c.target))</selection>
        <after>
        \(block(c.after))</after>

        Instruction: \(instruction)
        """
    }

    /// One round of a revision conversation: what the user asked and what the model replied.
    public struct Round: Sendable, Equatable {
        public var instruction: String
        public var result: String
        public init(instruction: String, result: String) { self.instruction = instruction; self.result = result }
    }

    /// The request for `instruction`, after any earlier `rounds` on the same selection.
    public static func request(model: String, context: Context, rounds: [Round], instruction: String, maxTokens: Int = 8192) -> ChatRequest {
        var messages: [ChatMessage] = []
        if let first = rounds.first {
            messages.append(.user(userPrompt(context, instruction: first.instruction)))
            messages.append(.assistant(first.result))
            for r in rounds.dropFirst() {
                messages.append(.user(revisionPrompt(r.instruction)))
                messages.append(.assistant(r.result))
            }
            messages.append(.user(revisionPrompt(instruction)))
        } else {
            messages.append(.user(userPrompt(context, instruction: instruction)))
        }
        return ChatRequest(model: model, system: systemPrompt, messages: messages, maxTokens: maxTokens)
    }

    static func revisionPrompt(_ instruction: String) -> String {
        "Revise your replacement: \(instruction)\nReply with the complete new text for the selected lines again, and nothing else."
    }

    // MARK: Reply

    /// Turns a (possibly partial) model reply into replacement text: drops a
    /// surrounding code fence and echoed selection tags. With `final`, the
    /// trailing newline is made to match the original selection's.
    public static func clean(_ reply: String, original: String, final: Bool = true) -> String {
        var lines = reply.components(separatedBy: "\n")
        func trim(_ l: String) -> String { l.trimmingCharacters(in: .whitespaces) }
        if let open = lines.firstIndex(where: { !trim($0).isEmpty }),
           lines[open].hasPrefix("```") || trim(lines[open]) == "<selection>" || (!final && open == lines.count - 1 && "```".hasPrefix(trim(lines[open]))) {
            lines.removeFirst(open + 1)
            // Only a fence opened at the top is closed at the bottom.
            if let close = lines.lastIndex(where: { !trim($0).isEmpty }) {
                let t = trim(lines[close])
                if t == "```" || t == "</selection>" || (!final && close == lines.count - 1 && "```".hasPrefix(t)) {
                    lines.removeSubrange(close...)
                    lines.append("")
                }
            }
        }
        var out = lines.joined(separator: "\n")
        guard final else { return out }
        // Trim trailing blank lines down to the original's newline convention.
        while out.hasSuffix("\n\n") && !original.hasSuffix("\n\n") { out.removeLast() }
        if original.hasSuffix("\n") {
            if !out.isEmpty && !out.hasSuffix("\n") { out += "\n" }
        } else if out.hasSuffix("\n") {
            out.removeLast()
        }
        return out
    }

    // MARK: Diff

    public enum LineKind: Sendable, Equatable { case same, removed, added }

    public struct Segment: Sendable, Equatable {
        public var kind: LineKind
        /// Lines without their terminators.
        public var lines: [String]
        public init(_ kind: LineKind, _ lines: [String]) { self.kind = kind; self.lines = lines }
    }

    /// Splits into lines without terminators; a final newline does not start an empty line.
    public static func lines(_ s: String) -> [String] {
        if s.isEmpty { return [] }
        var l = s.components(separatedBy: "\n")
        if s.hasSuffix("\n") { l.removeLast() }
        return l
    }

    /// Line diff (LCS). Within a changed block, removed lines come before
    /// added ones. Very large inputs fall back to remove-all / add-all.
    public static func diff(old: String, new: String) -> [Segment] {
        let a = lines(old), b = lines(new)
        var ops: [(LineKind, String)] = []
        if a.count * b.count > 4_000_000 {
            ops = a.map { (.removed, $0) } + b.map { (.added, $0) }
        } else {
            // lcs[i][j] = LCS length of a[i...] and b[j...]
            let n = a.count, m = b.count
            var lcs = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
            if n > 0 && m > 0 {
                for i in stride(from: n - 1, through: 0, by: -1) {
                    for j in stride(from: m - 1, through: 0, by: -1) {
                        lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                    }
                }
            }
            var i = 0, j = 0
            var removed: [String] = [], added: [String] = []
            func flush() {
                ops += removed.map { (.removed, $0) } + added.map { (.added, $0) }
                removed = []; added = []
            }
            while i < n || j < m {
                if i < n, j < m, a[i] == b[j] {
                    flush(); ops.append((.same, a[i])); i += 1; j += 1
                } else if j < m, i == n || lcs[i][j + 1] >= lcs[i + 1][j] {
                    added.append(b[j]); j += 1
                } else {
                    removed.append(a[i]); i += 1
                }
            }
            flush()
        }
        var segs: [Segment] = []
        for (k, l) in ops {
            if let last = segs.last, last.kind == k { segs[segs.count - 1].lines.append(l) } else { segs.append(Segment(k, [l])) }
        }
        return segs
    }

    /// While the reply streams in: all original lines as removed, then the reply so far as added.
    public static func streaming(old: String, partial: String) -> [Segment] {
        var segs: [Segment] = []
        let a = lines(old), b = lines(partial)
        if !a.isEmpty { segs.append(Segment(.removed, a)) }
        if !b.isEmpty { segs.append(Segment(.added, b)) }
        return segs
    }

    /// The text that stands in the editor while a diff is shown, and the
    /// UTF-16 range of each segment within it. Every line ends with a newline
    /// except, when `trailingNewline` is false, the very last one.
    public static func display(_ segments: [Segment], trailingNewline: Bool) -> (text: String, ranges: [(LineKind, NSRange)]) {
        var text = ""
        var ranges: [(LineKind, NSRange)] = []
        var loc = 0
        for s in segments where !s.lines.isEmpty {
            let chunk = s.lines.map { $0 + "\n" }.joined()
            let len = (chunk as NSString).length
            ranges.append((s.kind, NSRange(location: loc, length: len)))
            text += chunk
            loc += len
        }
        if !trailingNewline, text.hasSuffix("\n") {
            text.removeLast()
            if var last = ranges.popLast() { last.1.length -= 1; ranges.append(last) }
        }
        return (text, ranges)
    }

    public static func stats(_ segments: [Segment]) -> (added: Int, removed: Int) {
        segments.reduce((0, 0)) { acc, s in
            switch s.kind {
            case .added: (acc.0 + s.lines.count, acc.1)
            case .removed: (acc.0, acc.1 + s.lines.count)
            case .same: acc
            }
        }
    }

    // MARK: Offline demo

    /// What the offline demo provider replies: the selection with a comment
    /// above it that quotes the instruction, so the flow can be tried without a key.
    static func demoReply(for request: ChatRequest) -> String {
        let first = request.messages.first?.text ?? ""
        let instruction = request.messages.last.map { m -> String in
            let t = m.text
            if let r = t.range(of: "Instruction: ", options: .backwards) { return String(t[r.upperBound...]) }
            if let r = t.range(of: "Revise your replacement: ") { return String(t[r.upperBound...].prefix { $0 != "\n" }) }
            return t
        } ?? ""
        var target = ""
        if let s = first.range(of: "<selection>\n"), let e = first.range(of: "</selection>", range: s.upperBound..<first.endIndex) {
            target = String(first[s.upperBound..<e.lowerBound])
        }
        let header = first.prefix { $0 != "\n" }
        let language = header.range(of: "(", options: .backwards).map { r in String(header[r.upperBound...].dropLast()) } ?? ""
        let comment: (String) -> String = { text in
            switch language {
            case "Python", "Plain Text": "# " + text
            case "Markdown": "<!-- " + text + " -->"
            default: "// " + text
            }
        }
        let indent = String(target.prefix { $0 == " " || $0 == "\t" })
        return indent + comment("Kaimara demo: " + instruction.trimmingCharacters(in: .whitespacesAndNewlines)) + "\n" + target
    }
}
