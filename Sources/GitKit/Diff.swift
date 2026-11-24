import Foundation

public struct DiffLine: Sendable, Equatable, Hashable {
    public enum Kind: Sendable, Equatable, Hashable { case context, added, removed, noNewline }
    public let kind: Kind
    public let text: String
    public let oldLine: Int?
    public let newLine: Int?
}

public struct Hunk: Sendable, Equatable, Hashable, Identifiable {
    public let oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
    /// Text after the second `@@`, usually the enclosing function.
    public let section: String
    public let lines: [DiffLine]

    public var header: String {
        "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@\(section.isEmpty ? "" : " " + section)"
    }
    /// Identity based on content rather than position, so a hunk keeps its id
    /// when an earlier hunk in the same file is applied or reverted.
    public var id: String {
        var h = Hasher()
        for l in lines { h.combine(l.kind); h.combine(l.text) }
        return String(UInt(bitPattern: h.finalize()), radix: 36)
    }
    public var addedCount: Int { lines.filter { $0.kind == .added }.count }
    public var removedCount: Int { lines.filter { $0.kind == .removed }.count }

    /// The hunk rendered back into unified diff text.
    public var patchText: String {
        var s = "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@\(section.isEmpty ? "" : " " + section)\n"
        for l in lines {
            switch l.kind {
            case .context: s += " " + l.text + "\n"
            case .added: s += "+" + l.text + "\n"
            case .removed: s += "-" + l.text + "\n"
            case .noNewline: s += "\\ No newline at end of file\n"
            }
        }
        return s
    }
}

public struct FileDiff: Sendable, Equatable, Identifiable {
    public var oldPath: String?   // nil for added files
    public var newPath: String?   // nil for deleted files
    /// Raw `diff --git` header lines (mode, index, ---/+++), kept for patch rebuilding.
    public var headerLines: [String]
    public var hunks: [Hunk]
    public var isBinary: Bool

    public var path: String { newPath ?? oldPath ?? "" }
    public var id: String { path }
    public var isNewFile: Bool { oldPath == nil }
    public var isDeletedFile: Bool { newPath == nil }

    /// A complete patch containing only `hunk`, suitable for `git apply`.
    public func patch(for hunk: Hunk) -> String {
        headerLines.joined(separator: "\n") + "\n" + hunk.patchText
    }
    /// A complete patch with every hunk.
    public var patchText: String {
        headerLines.joined(separator: "\n") + "\n" + hunks.map(\.patchText).joined()
    }
}

public enum DiffParser {
    /// Parses unified `git diff` output (one or more files).
    public static func parse(_ text: String) -> [FileDiff] {
        var files: [FileDiff] = []
        var current: FileDiff?
        var hunkHeader: (Int, Int, Int, Int, String)?
        var hunkLines: [DiffLine] = []
        var oldNo = 0, newNo = 0

        func flushHunk() {
            if let h = hunkHeader {
                current?.hunks.append(Hunk(oldStart: h.0, oldCount: h.1, newStart: h.2, newCount: h.3, section: h.4, lines: hunkLines))
            }
            hunkHeader = nil
            hunkLines = []
        }
        func flushFile() {
            flushHunk()
            if let c = current { files.append(c) }
            current = nil
        }

        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        for line in lines {
            if line.hasPrefix("diff --git ") {
                flushFile()
                current = FileDiff(oldPath: nil, newPath: nil, headerLines: [line], hunks: [], isBinary: false)
                // Fallback paths from the diff line; refined by ---/+++ below.
                let rest = line.dropFirst("diff --git ".count)
                if let r = rest.range(of: " b/") {
                    current?.oldPath = String(rest[rest.startIndex..<r.lowerBound].dropFirst(2))
                    current?.newPath = String(rest[r.upperBound...])
                }
                continue
            }
            guard current != nil else { continue }
            if hunkHeader == nil || !(line.hasPrefix(" ") || line.hasPrefix("+") || line.hasPrefix("-") || line.hasPrefix("\\")) || line.hasPrefix("@@") {
                if line.hasPrefix("@@") {
                    flushHunk()
                    if let h = parseHunkHeader(line) {
                        hunkHeader = h
                        oldNo = h.0; newNo = h.2
                    }
                    continue
                }
                if hunkHeader == nil {
                    current?.headerLines.append(line)
                    if line.hasPrefix("--- ") {
                        let p = String(line.dropFirst(4))
                        current?.oldPath = p == "/dev/null" ? nil : stripPrefix(p)
                    } else if line.hasPrefix("+++ ") {
                        let p = String(line.dropFirst(4))
                        current?.newPath = p == "/dev/null" ? nil : stripPrefix(p)
                    } else if line.hasPrefix("new file mode") {
                        current?.oldPath = nil
                    } else if line.hasPrefix("deleted file mode") {
                        current?.newPath = nil
                    } else if line.hasPrefix("Binary files") || line.hasPrefix("GIT binary patch") {
                        current?.isBinary = true
                    }
                    continue
                }
            }
            // Inside a hunk.
            switch line.first {
            case " ":
                hunkLines.append(DiffLine(kind: .context, text: String(line.dropFirst()), oldLine: oldNo, newLine: newNo))
                oldNo += 1; newNo += 1
            case "+":
                hunkLines.append(DiffLine(kind: .added, text: String(line.dropFirst()), oldLine: nil, newLine: newNo))
                newNo += 1
            case "-":
                hunkLines.append(DiffLine(kind: .removed, text: String(line.dropFirst()), oldLine: oldNo, newLine: nil))
                oldNo += 1
            case "\\":
                hunkLines.append(DiffLine(kind: .noNewline, text: "", oldLine: nil, newLine: nil))
            default:
                break
            }
        }
        flushFile()
        return files
    }

    private static func stripPrefix(_ p: String) -> String {
        var s = p
        if s.hasSuffix("\t") { s.removeLast() }
        if s.hasPrefix("a/") || s.hasPrefix("b/") { return String(s.dropFirst(2)) }
        return s
    }

    static func parseHunkHeader(_ line: String) -> (Int, Int, Int, Int, String)? {
        // @@ -a[,b] +c[,d] @@ section
        let scanner = Scanner(string: line)
        guard scanner.scanString("@@ -") != nil, let a = scanner.scanInt() else { return nil }
        var b = 1
        if scanner.scanString(",") != nil { b = scanner.scanInt() ?? 1 }
        guard scanner.scanString("+") != nil, let c = scanner.scanInt() else { return nil }
        var d = 1
        if scanner.scanString(",") != nil { d = scanner.scanInt() ?? 1 }
        guard scanner.scanString("@@") != nil else { return nil }
        let rest = String(line[scanner.currentIndex...]).trimmingCharacters(in: .whitespaces)
        return (a, b, c, d, rest)
    }
}
