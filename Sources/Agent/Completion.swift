import Foundation
import Providers

/// Inline autocomplete ("ghost text"): what to send for a suggestion at the
/// caret, and how to turn the model's reply into text that can be inserted
/// there as is.
public enum Completion {
    /// Prefixes the system prompt so the demo provider can recognise the request.
    public static let marker = "[kaimara-autocomplete]"
    /// A suggestion longer than this is cut (the rest rarely gets accepted).
    public static let maxLines = 8

    public struct Context: Sendable, Equatable {
        public var path: String
        public var language: String
        /// Text before the caret, cut at a line start.
        public var prefix: String
        /// Text after the caret, cut at a line end.
        public var suffix: String
        public init(path: String, language: String, prefix: String, suffix: String) {
            self.path = path; self.language = language; self.prefix = prefix; self.suffix = suffix
        }

        /// The caret's line up to the caret.
        public var linePrefix: String {
            guard let nl = prefix.lastIndex(of: "\n") else { return prefix }
            return String(prefix[prefix.index(after: nl)...])
        }
    }

    /// Suggest only where ghost text cannot cover anything: at the end of a
    /// line (trailing spaces aside), on a line that has code before the caret
    /// or on a fresh line under one that does.
    public static func shouldSuggest(text: NSString, caret: Int) -> Bool {
        guard caret >= 0, caret <= text.length else { return false }
        let line = text.lineRange(for: NSRange(location: caret, length: 0))
        var end = NSMaxRange(line)
        while end > line.location, [0x0A, 0x0D].contains(text.character(at: end - 1)) { end -= 1 }
        let rest = text.substring(with: NSRange(location: caret, length: max(0, end - caret)))
        guard rest.allSatisfy({ $0 == " " || $0 == "\t" }) else { return false }
        let before = text.substring(with: NSRange(location: line.location, length: caret - line.location))
        if !before.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        guard line.location > 0 else { return false }
        let prev = text.lineRange(for: NSRange(location: line.location - 1, length: 0))
        return !text.substring(with: prev).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func context(text: NSString, caret: Int, path: String, language: String,
                               maxBefore: Int = 6_000, maxAfter: Int = 2_000) -> Context {
        var start = max(0, caret - maxBefore)
        if start > 0 {
            let next = text.lineRange(for: NSRange(location: start, length: 0))
            start = min(NSMaxRange(next), caret)
        }
        var end = min(text.length, caret + maxAfter)
        if end < text.length {
            end = max(caret, text.lineRange(for: NSRange(location: end, length: 0)).location)
        }
        return Context(path: path, language: language,
                       prefix: text.substring(with: NSRange(location: start, length: caret - start)),
                       suffix: text.substring(with: NSRange(location: caret, length: end - caret)))
    }

    public static let systemPrompt = marker + """
     You are the autocomplete engine of a code editor. You see the code before and after the cursor. \
    Reply with ONLY the text to insert at the cursor: no explanation, no code fences, and do not repeat \
    any text that is already before or after the cursor. Finish the current line, or the small block it \
    starts (at most \(maxLines) lines), in the file's own style and indentation. If nothing useful fits, \
    reply with nothing.
    """

    public static func request(model: String, context c: Context) -> ChatRequest {
        let user = """
        File: \(c.path) (\(c.language))
        <before_cursor>
        \(c.prefix)</before_cursor>
        <after_cursor>
        \(c.suffix)</after_cursor>
        Text to insert at the cursor:
        """
        return ChatRequest(model: model, system: systemPrompt, messages: [.user(user)], maxTokens: 256)
    }

    /// Makes a reply insertable at the caret: no fences or tags, no echo of
    /// the line already typed, no trailing lines the text after the caret
    /// already has (a closing brace, typically), at most `maxLines` lines,
    /// no trailing newline. Empty when there is nothing to suggest.
    public static func clean(_ reply: String, context c: Context) -> String {
        var s = reply.replacingOccurrences(of: "\r\n", with: "\n")
        for tag in ["<before_cursor>", "</before_cursor>", "<after_cursor>", "</after_cursor>", "<cursor>", "</cursor>"] {
            s = s.replacingOccurrences(of: tag, with: "")
        }
        // A fenced reply: keep what is inside.
        var lines = s.components(separatedBy: "\n")
        if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           lines[first].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
            lines.removeFirst(first + 1)
            if let close = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) {
                lines.removeSubrange(close...)
            }
            s = lines.joined(separator: "\n")
        }
        // The model repeated the line typed so far.
        let typed = c.linePrefix
        let typedTrimmed = String(typed.drop { $0 == " " || $0 == "\t" })
        if !typedTrimmed.isEmpty {
            if s.hasPrefix(typed) { s.removeFirst(typed.count) }
            else if s.hasPrefix(typedTrimmed) { s.removeFirst(typedTrimmed.count) }
        } else if !typed.isEmpty, s.hasPrefix(typed) {
            s.removeFirst(typed.count)   // the indentation, already there
        }
        // Nothing but trailing whitespace at the end.
        lines = s.components(separatedBy: "\n").map { l in
            var l = l
            while l.last == " " || l.last == "\t" { l.removeLast() }
            return l
        }
        while lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        if lines.count > maxLines { lines = Array(lines.prefix(maxLines)) }
        // Drop trailing lines that the text after the caret starts with.
        let after = c.suffix.components(separatedBy: "\n").dropFirst()   // the rest of the caret's line is blank
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // The longest overlap (up to 3 lines) between the suggestion's end and what follows.
        for n in stride(from: min(3, lines.count - 1, after.count), through: 1, by: -1) {
            let tail = lines.suffix(n).map { $0.trimmingCharacters(in: .whitespaces) }
            if !tail.contains(where: \.isEmpty), tail == Array(after.prefix(n)) { lines.removeLast(n); break }
        }
        while lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        let out = lines.joined(separator: "\n")
        return out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : out
    }

    /// The offline demo's suggestion: a comment that says where it came from;
    /// on a fresh line, two lines (to show a multi-line suggestion).
    static func demoReply(for request: ChatRequest) -> String {
        let text = request.messages.last?.text ?? ""
        guard let open = text.range(of: "<before_cursor>\n"), let close = text.range(of: "</before_cursor>") else { return "" }
        let prefix = String(text[open.upperBound..<close.lowerBound])
        let line = prefix.components(separatedBy: "\n").last ?? ""
        let comment = line.contains("#") || text.contains("(Python)") ? "#" : "//"
        if line.trimmingCharacters(in: .whitespaces).isEmpty {
            return "\(comment) Suggested by the offline demo.\n\(line)\(comment) Tab accepts, Esc dismisses."
        }
        return "  \(comment) suggested by the offline demo"
    }
}
