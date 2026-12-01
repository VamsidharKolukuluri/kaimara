import Foundation

/// Which variable values to show beside which lines while a program is
/// paused: on each line of the function so far, the variables it mentions.
public enum InlineValues {
    /// - Parameters:
    ///   - lines: the file's lines.
    ///   - pausedLine: the 1-based line the program is paused on.
    ///   - values: the frame's variables by name.
    /// - Returns: text to show after a line ("total = 6   n = 3"), by 1-based line.
    public static func notes(lines: [String], pausedLine: Int, values: [String: String],
                             maxPerLine: Int = 4, maxValueLength: Int = 32) -> [Int: String] {
        guard pausedLine >= 1, pausedLine <= lines.count, !values.isEmpty else { return [:] }
        var out: [Int: String] = [:]
        for n in span(lines: lines, pausedLine: pausedLine) {
            var seen: [String] = []
            for name in identifiers(in: lines[n - 1]) where values[name] != nil && !seen.contains(name) {
                seen.append(name)
                if seen.count == maxPerLine { break }
            }
            guard !seen.isEmpty else { continue }
            // A bare address says least, and the page edge cuts notes short: those go last.
            seen = seen.filter { !isAddress(values[$0]!) } + seen.filter { isAddress(values[$0]!) }
            out[n] = seen.map { "\($0) = \(short(values[$0]!, maxValueLength))" }.joined(separator: "   ")
        }
        return out
    }

    /// The lines of the function the program is in, from its first line to the paused one:
    /// upwards until a line that starts at the margin (the signature), at most 80 lines.
    static func span(lines: [String], pausedLine: Int) -> ClosedRange<Int> {
        func startsAtMargin(_ line: String) -> Bool {
            guard let first = line.first, !first.isWhitespace else { return false }
            let t = line.trimmingCharacters(in: .whitespaces)
            return t != "{" && t != "}" && !t.hasPrefix("#") && !t.hasPrefix("//")
        }
        let floor = max(1, pausedLine - 80)
        // Code at the margin itself (a script's top level): the lines just above belong to the same run.
        if startsAtMargin(lines[pausedLine - 1]) { return max(1, pausedLine - 30)...pausedLine }
        var first = pausedLine
        while first > floor {
            first -= 1
            if startsAtMargin(lines[first - 1]) { break }
        }
        return first...pausedLine
    }

    /// The identifiers of a line of code, in order, skipping string literals and trailing comments.
    static func identifiers(in line: String) -> [String] {
        var out: [String] = []
        var word = ""
        var quote: Character?
        var previous: Character?
        var escaped = false
        func flush() {
            if let first = word.first, !first.isNumber, first != "\u{0}" { out.append(word) }
            word = ""
        }
        for c in line {
            defer { previous = c }
            if let q = quote {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == q { quote = nil }
                continue
            }
            if c == "\"" || c == "'" { flush(); quote = c; continue }
            if c == "#" && out.isEmpty && word.isEmpty { return out }               // a preprocessor line or a Python comment
            if c == "#" && previous?.isWhitespace == true { flush(); return out }   // a trailing Python comment
            if c == "/" && previous == "/" { flush(); return out }
            if c.isLetter || c.isNumber || c == "_" { word.append(c) } else {
                // `p.x` and `p->x`: the part after the dot is a member, not a variable.
                let member = c == "." || (c == ">" && previous == "-")
                flush()
                if member { word = "\u{0}" }
            }
        }
        flush()
        return out
    }

    static func isAddress(_ value: String) -> Bool {
        value.hasPrefix("0x") && value.count > 2 && value.dropFirst(2).allSatisfy(\.isHexDigit)
    }

    static func short(_ value: String, _ limit: Int) -> String {
        let one = value.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return one.count > limit ? String(one.prefix(limit - 1)) + "…" : one
    }
}
