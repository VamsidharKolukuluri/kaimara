import Foundation

/// `@path` and `@path:12-20` in a prompt: files (or line ranges) the user
/// wants the agent to see, attached to the message like the editor
/// extensions do.
public enum Mentions {
    public struct Mention: Equatable, Sendable {
        public var path: String
        public var lines: ClosedRange<Int>?
        public init(path: String, lines: ClosedRange<Int>? = nil) { self.path = path; self.lines = lines }
        public var token: String { "@" + path + (lines.map { $0.lowerBound == $0.upperBound ? ":\($0.lowerBound)" : ":\($0.lowerBound)-\($0.upperBound)" } ?? "") }
    }

    /// Mentions in order, without duplicates. An `@` must start the text or follow whitespace.
    public static func parse(_ text: String) -> [Mention] {
        let re = try! NSRegularExpression(pattern: #"(?<![^\s(\[])@([A-Za-z0-9_./\-]+[A-Za-z0-9_\-])(?::(\d+)(?:-(\d+))?)?"#)
        let ns = text as NSString
        var out: [Mention] = []
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let path = ns.substring(with: m.range(at: 1))
            var lines: ClosedRange<Int>?
            if m.range(at: 2).location != NSNotFound, let a = Int(ns.substring(with: m.range(at: 2))) {
                let b = m.range(at: 3).location != NSNotFound ? Int(ns.substring(with: m.range(at: 3))) ?? a : a
                lines = min(a, b)...max(a, b)
            }
            let mention = Mention(path: path, lines: lines)
            if !out.contains(mention) { out.append(mention) }
        }
        return out
    }

    /// The text to attach for each mention that names a readable file in the
    /// workspace (others are left as words). Capped per file and in total.
    public static func attachments(for mentions: [Mention], in workspace: Workspace,
                                   perFile: Int = 24_000, total: Int = 60_000) -> [EditorContext.Attachment] {
        var out: [EditorContext.Attachment] = []
        var used = 0
        for m in mentions {
            guard used < total, let text = try? workspace.readText(m.path) else { continue }
            var lines = text.components(separatedBy: "\n")
            if text.hasSuffix("\n") { lines.removeLast() }
            var first = 1
            if let r = m.lines {
                let a = max(1, r.lowerBound), b = min(lines.count, r.upperBound)
                guard a <= b else { continue }
                lines = Array(lines[(a - 1)...(b - 1)]); first = a
            }
            var body = lines.joined(separator: "\n")
            var truncated = false
            let cap = min(perFile, total - used)
            if body.count > cap { body = String(body.prefix(cap)); truncated = true }
            used += body.count
            out.append(.init(path: m.path, firstLine: first, text: body, truncated: truncated))
        }
        return out
    }
}
