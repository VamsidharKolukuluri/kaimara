import Foundation

/// What the user is looking at, sent with each agent message so "this
/// function" or "fix the selection" needs no copy-pasting: the active file
/// and caret, the selected lines (or a window around the caret), the open
/// tabs and the uncommitted changes. Rendered as a `<context>` block before
/// the user's words; the transcript and checkpoint labels show only the words.
public struct EditorContext: Sendable, Equatable {
    public var activeFile: String?
    public var language: String?
    public var caretLine: Int?
    /// Selected text, whole lines, with the first line's number.
    public var selection: (text: String, firstLine: Int)?
    /// Lines around the caret when nothing is selected, with the first line's number.
    public var excerpt: (text: String, firstLine: Int)?
    public var openFiles: [String]
    /// Short git status lines, e.g. "M src/a.swift", "?? notes.md".
    public var changes: [String]
    /// The last lines of the terminal the user has open (title, text).
    public var terminal: (title: String, text: String)?
    /// Files (or line ranges) the user @-mentioned.
    public var attachments: [Attachment] = []

    public struct Attachment: Sendable, Equatable {
        public var path: String
        public var firstLine: Int
        public var text: String
        public var truncated: Bool
        public init(path: String, firstLine: Int, text: String, truncated: Bool = false) {
            self.path = path; self.firstLine = firstLine; self.text = text; self.truncated = truncated
        }
    }

    public init(activeFile: String? = nil, language: String? = nil, caretLine: Int? = nil,
                selection: (text: String, firstLine: Int)? = nil, excerpt: (text: String, firstLine: Int)? = nil,
                openFiles: [String] = [], changes: [String] = [], terminal: (title: String, text: String)? = nil,
                attachments: [Attachment] = []) {
        self.activeFile = activeFile; self.language = language; self.caretLine = caretLine
        self.selection = selection; self.excerpt = excerpt; self.openFiles = openFiles; self.changes = changes
        self.terminal = terminal
        self.attachments = attachments
    }

    public static func == (a: EditorContext, b: EditorContext) -> Bool {
        a.activeFile == b.activeFile && a.language == b.language && a.caretLine == b.caretLine
            && a.selection?.text == b.selection?.text && a.selection?.firstLine == b.selection?.firstLine
            && a.excerpt?.text == b.excerpt?.text && a.excerpt?.firstLine == b.excerpt?.firstLine
            && a.openFiles == b.openFiles && a.changes == b.changes
            && a.terminal?.title == b.terminal?.title && a.terminal?.text == b.terminal?.text
            && a.attachments == b.attachments
    }

    public var isEmpty: Bool { activeFile == nil && openFiles.isEmpty && changes.isEmpty && terminal == nil && attachments.isEmpty }

    /// Terminal output is capped separately, by lines and characters (the end is kept).
    public static let maxTerminalLines = 40
    public static let maxTerminalCharacters = 4_000

    /// Caps keep the block small: about 8k characters of code at most.
    public static let maxCodeCharacters = 8_000
    public static let maxListed = 30

    /// One line for the panel: what will be attached.
    public var summary: String {
        var parts: [String] = []
        if let f = activeFile {
            let name = (f as NSString).lastPathComponent
            if let s = selection {
                let n = Self.lineCount(s.text)
                parts.append(n == 1 ? "\(name):\(s.firstLine)" : "\(name):\(s.firstLine)–\(s.firstLine + n - 1)")
            } else if let c = caretLine {
                parts.append("\(name):\(c)")
            } else {
                parts.append(name)
            }
        }
        if !changes.isEmpty { parts.append("\(changes.count) changed \(changes.count == 1 ? "file" : "files")") }
        if terminal != nil { parts.append("terminal") }
        if !attachments.isEmpty { parts.append(attachments.count == 1 ? "1 attached file" : "\(attachments.count) attached files") }
        return parts.joined(separator: " · ")
    }

    public func rendered() -> String {
        var out = ["<context>"]
        if let f = activeFile {
            var line = "The user is looking at \(f)"
            if let l = language { line += " (\(l))" }
            if let c = caretLine { line += ", caret on line \(c)" }
            out.append(line + ".")
            if let s = selection {
                let n = Self.lineCount(s.text)
                out.append(n == 1 ? "Selected line \(s.firstLine):" : "Selected lines \(s.firstLine)-\(s.firstLine + n - 1):")
                out.append(Self.numbered(s.text, from: s.firstLine))
            } else if let e = excerpt {
                let n = Self.lineCount(e.text)
                out.append("Lines \(e.firstLine)-\(e.firstLine + n - 1) around the caret:")
                out.append(Self.numbered(e.text, from: e.firstLine))
            }
        }
        let others = openFiles.filter { $0 != activeFile }
        if !others.isEmpty { out.append("Other open tabs: " + others.prefix(Self.maxListed).joined(separator: ", ")) }
        if !changes.isEmpty {
            var l = "Uncommitted changes: " + changes.prefix(Self.maxListed).joined(separator: ", ")
            if changes.count > Self.maxListed { l += ", and \(changes.count - Self.maxListed) more" }
            out.append(l)
        }
        if let t = terminal {
            out.append("Last lines in the user's terminal (\(t.title)):")
            out.append(Self.tail(t.text))
        }
        for a in attachments {
            let n = Self.lineCount(a.text)
            let range = a.firstLine == 1 && !a.truncated ? "" : " lines=\"\(a.firstLine)-\(a.firstLine + n - 1)\""
            out.append("<file path=\"\(a.path)\"\(range)>")
            out.append(Self.numbered(a.text, from: a.firstLine, cap: .max) + (a.truncated ? "\n    … (truncated)" : ""))
            out.append("</file>")
        }
        out.append("</context>")
        return out.joined(separator: "\n")
    }

    /// The message sent to the model: the context block, then the user's words.
    public func message(_ prompt: String) -> String {
        isEmpty ? prompt : rendered() + "\n\n" + prompt
    }

    /// The user's words from a message that may start with a context block.
    public static func stripped(_ message: String) -> String {
        guard message.hasPrefix("<context>"), let end = message.range(of: "</context>") else { return message }
        return String(message[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lines formatted like read_file output ("    12\tcode"), cut at the character cap.
    static func numbered(_ text: String, from first: Int, cap: Int = maxCodeCharacters) -> String {
        var lines = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { lines.removeLast() }
        var out: [String] = []
        var used = 0
        for (i, l) in lines.enumerated() {
            used += l.count + 8
            if used > cap { out.append("    … (\(lines.count - i) more lines)"); break }
            out.append(String(repeating: " ", count: max(0, 6 - String(first + i).count)) + "\(first + i)\t\(l)")
        }
        return out.joined(separator: "\n")
    }

    /// The end of terminal output, within the line and character caps.
    static func tail(_ text: String) -> String {
        var lines = Array(text.components(separatedBy: "\n").suffix(maxTerminalLines))
        while lines.joined(separator: "\n").count > maxTerminalCharacters, lines.count > 1 { lines.removeFirst() }
        var s = lines.joined(separator: "\n")
        if s.count > maxTerminalCharacters { s = String(s.suffix(maxTerminalCharacters)) }
        return s
    }

    static func lineCount(_ s: String) -> Int {
        let n = s.components(separatedBy: "\n").count
        return s.hasSuffix("\n") ? max(1, n - 1) : n
    }
}
