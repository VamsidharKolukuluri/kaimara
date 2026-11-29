import Foundation

/// Splits a reply into prose and fenced code blocks (for Copy / Insert).
/// A fence still open (the reply is streaming) counts as a code block.
public enum ReplyText {
    public enum Segment: Equatable, Sendable { case text(String), code(language: String, code: String) }

    public static func segments(_ s: String) -> [Segment] {
        var out: [Segment] = []
        var buf: [String] = []
        var code: [String]?
        var lang = ""
        for line in s.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                if code == nil {
                    if !buf.isEmpty { out.append(.text(buf.joined(separator: "\n"))); buf = [] }
                    code = []; lang = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                } else {
                    out.append(.code(language: lang, code: code!.joined(separator: "\n"))); code = nil
                }
                continue
            }
            if code != nil { code!.append(line) } else { buf.append(line) }
        }
        if let code { out.append(.code(language: lang, code: code.joined(separator: "\n"))) }
        if !buf.isEmpty { out.append(.text(buf.joined(separator: "\n"))) }
        return out.filter { if case .text(let t) = $0 { return !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }; return true }
    }
}
