import Foundation

/// Project-wide find (and replace) with the editor's usual options: match
/// case, whole word, regular expression, and files to include or exclude.
public struct ProjectSearch: Sendable {
    public struct Options: Sendable, Equatable {
        public var query: String
        public var caseSensitive = false
        public var wholeWord = false
        public var regex = false
        /// Comma-separated globs, e.g. `src/**, *.md`. Empty: every file.
        public var include = ""
        /// Comma-separated globs, e.g. `*.min.js, build`. Added to .gitignore.
        public var exclude = ""
        public init(query: String, caseSensitive: Bool = false, wholeWord: Bool = false, regex: Bool = false,
                    include: String = "", exclude: String = "") {
            self.query = query; self.caseSensitive = caseSensitive; self.wholeWord = wholeWord
            self.regex = regex; self.include = include; self.exclude = exclude
        }
    }

    /// One matching line, with every match on it (UTF-16 ranges in `text`).
    public struct Hit: Sendable, Equatable {
        public let path: String
        public let line: Int
        public let text: String
        public let matches: [NSRange]
    }

    public let options: Options
    public let pattern: NSRegularExpression
    private let includes: [Glob]
    private let excludes: [Glob]

    public init(_ options: Options) throws {
        guard !options.query.isEmpty else { throw WorkspaceError("query is empty") }
        self.options = options
        var source = options.regex ? options.query : NSRegularExpression.escapedPattern(for: options.query)
        if options.wholeWord { source = "(?<![\\p{L}\\p{N}_])(?:\(source))(?![\\p{L}\\p{N}_])" }
        do {
            pattern = try NSRegularExpression(pattern: source, options: options.caseSensitive ? [] : [.caseInsensitive])
        } catch {
            throw WorkspaceError("invalid regular expression")
        }
        includes = Glob.list(options.include)
        excludes = Glob.list(options.exclude)
    }

    /// Whether `path` (relative to the root) passes the include and exclude globs.
    public func accepts(_ path: String) -> Bool {
        if excludes.contains(where: { $0.matches(path) }) { return false }
        return includes.isEmpty || includes.contains { $0.matches(path) }
    }

    /// The matches in one line (empty matches skipped).
    public func matches(in line: String) -> [NSRange] {
        pattern.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
            .map(\.range).filter { $0.length > 0 }
    }

    /// Every matching line in `text`, for the file at `path`.
    public func hits(in text: String, path: String, limit: Int = .max) -> [Hit] {
        var out: [Hit] = []
        for (i, line) in text.components(separatedBy: "\n").enumerated() {
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
            let m = matches(in: line)
            guard !m.isEmpty else { continue }
            // Long lines (minified files) are cut; matches past the cut are dropped.
            let shown = String(line.prefix(400))
            let len = (shown as NSString).length
            out.append(Hit(path: path, line: i + 1, text: shown, matches: m.filter { NSMaxRange($0) <= len }))
            if out.count >= limit { break }
        }
        return out
    }

    /// Searches every text file in the workspace (ignored files skipped),
    /// up to `limit` lines. `overrides` supplies the text of files open with
    /// unsaved changes, so the results match what the editor shows.
    public func run(in workspace: Workspace, limit: Int = 2_000, overrides: [String: String] = [:]) throws -> [Hit] {
        var hits: [Hit] = []
        for file in try workspace.listFiles(limit: 50_000) where accepts(file) {
            if Task.isCancelled { break }
            let text: String
            if let o = overrides[file] {
                text = o
            } else {
                guard let url = try? workspace.resolve(file),
                      let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                      (attrs[.size] as? Int ?? 0) <= 2_000_000,
                      let data = try? Data(contentsOf: url), !data.prefix(8192).contains(0) else { continue }
                text = String(decoding: data, as: UTF8.self)
            }
            hits += self.hits(in: text, path: file, limit: limit - hits.count)
            if hits.count >= limit { break }
        }
        return hits
    }

    /// `text` with every match replaced; in regex mode `$1` refers to groups.
    public func replacing(in text: String, with replacement: String) -> (text: String, count: Int) {
        let ns = text as NSString
        let all = pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).filter { $0.range.length > 0 }
        guard !all.isEmpty else { return (text, 0) }
        let template = options.regex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        let out = NSMutableString(string: text)
        for m in all.reversed() {
            out.replaceCharacters(in: m.range, with: pattern.replacementString(for: m, in: text, offset: 0, template: template))
        }
        return (out as String, all.count)
    }

    /// Every match in `text`, in file (UTF-16) coordinates, matched line by
    /// line (so `^` and `$` mean the line), up to `limit`.
    public func ranges(in text: String, limit: Int = 20_000) -> [NSRange] {
        var out: [NSRange] = []
        var offset = 0
        for raw in text.components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            for r in matches(in: line) {
                out.append(NSRange(location: r.location + offset, length: r.length))
                if out.count >= limit { return out }
            }
            offset += (raw as NSString).length + 1
        }
        return out
    }

    public struct Edit: Sendable, Equatable {
        public let range: NSRange
        public let text: String
    }

    /// The replacements for `text`, in file (UTF-16) coordinates, matched line
    /// by line as the results show them: every match, the matches on one
    /// line, or one match on one line (by its index on that line).
    public func edits(in text: String, with replacement: String, line only: Int? = nil, match index: Int? = nil) -> [Edit] {
        var out: [Edit] = []
        var offset = 0
        for (i, raw) in text.components(separatedBy: "\n").enumerated() {
            defer { offset += (raw as NSString).length + 1 }
            if let only, i + 1 != only { continue }
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            for (j, r) in matches(in: line).enumerated() where index == nil || index == j {
                out.append(Edit(range: NSRange(location: r.location + offset, length: r.length),
                                text: self.replacement(for: r, in: line, with: replacement)))
            }
        }
        return out
    }

    /// `text` with `edits` applied.
    public static func apply(_ edits: [Edit], to text: String) -> String {
        let out = NSMutableString(string: text)
        for e in edits.sorted(by: { $0.range.location > $1.range.location }) { out.replaceCharacters(in: e.range, with: e.text) }
        return out as String
    }

    /// What one match becomes (for the preview in the results).
    public func replacement(for range: NSRange, in line: String, with replacement: String) -> String {
        let template = options.regex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        guard let m = pattern.firstMatch(in: line, range: NSRange(location: range.location, length: (line as NSString).length - range.location)),
              m.range == range else { return replacement }
        return pattern.replacementString(for: m, in: line, offset: 0, template: template)
    }
}

/// A path glob: `*` within a name, `**` across folders, `?` one character.
/// A glob without a slash matches any file or folder name on the path
/// (`*.md`, `build`); one with a slash matches from the root (`src/**/*.ts`);
/// a folder matches everything inside it.
public struct Glob: Sendable {
    let regex: NSRegularExpression
    let anyName: Bool

    public init?(_ raw: String) {
        var g = raw.trimmingCharacters(in: .whitespaces)
        if g.hasPrefix("./") { g.removeFirst(2) }
        if g.hasPrefix("/") { g.removeFirst() }
        while g.hasSuffix("/") { g.removeLast() }
        guard !g.isEmpty else { return nil }
        anyName = !g.contains("/")
        var re = "^"
        var chars = Array(g)[...]
        while let c = chars.popFirst() {
            switch c {
            case "*":
                if chars.first == "*" {
                    chars.removeFirst()
                    if chars.first == "/" { chars.removeFirst(); re += "(?:.*/)?" } else { re += ".*" }
                } else { re += "[^/]*" }
            case "?": re += "[^/]"
            case "{":
                // {a,b} alternatives (no nesting).
                var alt = ""
                while let d = chars.popFirst(), d != "}" { alt.append(d) }
                re += "(?:" + alt.split(separator: ",").map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "|") + ")"
            default: re += NSRegularExpression.escapedPattern(for: String(c))
            }
        }
        re += "(?:/.*)?$"
        guard let r = try? NSRegularExpression(pattern: re) else { return nil }
        regex = r
    }

    /// Comma-separated globs (commas inside `{a,b}` don't split).
    public static func list(_ s: String) -> [Glob] {
        var parts: [String] = [], cur = "", depth = 0
        for c in s {
            if c == "{" { depth += 1 } else if c == "}" { depth = max(0, depth - 1) }
            if c == ",", depth == 0 { parts.append(cur); cur = "" } else { cur.append(c) }
        }
        parts.append(cur)
        return parts.compactMap { Glob($0) }
    }

    public func matches(_ path: String) -> Bool {
        if anyName {
            // Any trailing part of the path that starts at a name: a/b/c.md → c.md, b/c.md, a/b/c.md.
            let parts = path.split(separator: "/")
            return parts.indices.contains { i in test(parts[i...].joined(separator: "/")) }
        }
        return test(path)
    }

    private func test(_ s: String) -> Bool {
        regex.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }
}
