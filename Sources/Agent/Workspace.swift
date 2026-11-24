import Foundation
import GitKit

public struct WorkspaceError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ d: String) { description = d }
}

/// File-system operations the agent's tools perform, confined to one root.
public struct Workspace: Sendable {
    public let root: URL
    private let resolvedRoot: String
    public var maxReadBytes = 400_000

    public init(root: URL) {
        self.root = root.standardizedFileURL
        resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public var git: Git? {
        Git.discoverRoot(from: root) != nil ? Git(root: root) : nil
    }

    /// Resolves a workspace-relative (or absolute, inside the root) path.
    /// Rejects anything that escapes the root, including via `..` or a
    /// symlink, and anything inside `.git`.
    public func resolve(_ path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw WorkspaceError("path is empty") }
        let candidate: URL = trimmed.hasPrefix("/")
            ? URL(fileURLWithPath: trimmed).standardizedFileURL
            : root.appendingPathComponent(trimmed).standardizedFileURL
        // Resolve symlinks on the deepest existing ancestor.
        var existing = candidate
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path) && existing.path != "/" {
            suffix.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath().standardizedFileURL
        for s in suffix { resolved.appendPathComponent(s) }
        let p = resolved.path
        guard p == resolvedRoot || p.hasPrefix(resolvedRoot + "/") else {
            throw WorkspaceError("path '\(path)' is outside the workspace")
        }
        let rel = relativePath(of: resolved)
        if rel == ".git" || rel.hasPrefix(".git/") { throw WorkspaceError("the .git directory is off limits") }
        return resolved
    }

    public func relativePath(of url: URL) -> String {
        let p = url.resolvingSymlinksInPath().standardizedFileURL.path
        if p == resolvedRoot { return "." }
        if p.hasPrefix(resolvedRoot + "/") { return String(p.dropFirst(resolvedRoot.count + 1)) }
        return p
    }

    // MARK: Listing

    static let skippedDirectories: Set<String> = [".git", ".build", "node_modules", ".swiftpm", "DerivedData", "__pycache__", ".venv", "build", "dist", "target"]

    /// Workspace files (relative paths), honoring .gitignore when in a repo.
    public func listFiles(under subpath: String? = nil, limit: Int = 2000) throws -> [String] {
        var files: [String]
        if let git, let all = try? git.listFiles() {
            // Paths from git are relative to the repo root, which may be above the workspace.
            let repoRoot = git.root.resolvingSymlinksInPath().path
            let prefix = resolvedRoot == repoRoot ? "" : String(resolvedRoot.dropFirst(repoRoot.count + 1)) + "/"
            files = all.compactMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
        } else {
            files = []
            let fm = FileManager.default
            if let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                for case let url as URL in e {
                    if Self.skippedDirectories.contains(url.lastPathComponent) { e.skipDescendants(); continue }
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
                    files.append(relativePath(of: url))
                    if files.count > 20_000 { break }
                }
            }
        }
        if let subpath, !subpath.isEmpty, subpath != "." {
            let rel = relativePath(of: try resolve(subpath))
            files = files.filter { $0 == rel || $0.hasPrefix(rel + "/") }
        }
        files.sort()
        return Array(files.prefix(limit))
    }

    // MARK: Reading

    public func readText(_ path: String) throws -> String {
        let url = try resolve(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { throw WorkspaceError("file not found: \(path)") }
        guard !isDir.boolValue else { throw WorkspaceError("\(path) is a directory") }
        let data = try Data(contentsOf: url)
        guard data.count <= maxReadBytes else { throw WorkspaceError("\(path) is too large (\(data.count) bytes)") }
        guard !data.prefix(8192).contains(0) else { throw WorkspaceError("\(path) looks like a binary file") }
        return String(decoding: data, as: UTF8.self)
    }

    /// File contents with 1-based line numbers (`  12\t...`), optionally a range.
    public func readNumbered(_ path: String, startLine: Int? = nil, endLine: Int? = nil) throws -> String {
        let text = try readText(path)
        var lines = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { lines.removeLast() }
        let start = max(1, startLine ?? 1)
        let end = min(lines.count, endLine ?? lines.count)
        guard start <= max(end, 1) else { return "" }
        if lines.isEmpty { return "" }
        return (start...end).map { String(format: "%6d\t", $0) + lines[$0 - 1] }.joined(separator: "\n")
    }

    // MARK: Searching

    public struct SearchHit: Sendable, Equatable { public let path: String; public let line: Int; public let text: String }

    public func search(_ query: String, under subpath: String? = nil, regex: Bool = false,
                       caseSensitive: Bool = false, limit: Int = 200) throws -> [SearchHit] {
        guard !query.isEmpty else { throw WorkspaceError("query is empty") }
        let re: NSRegularExpression? = regex
            ? try NSRegularExpression(pattern: query, options: caseSensitive ? [] : [.caseInsensitive]) : nil
        var hits: [SearchHit] = []
        for file in try listFiles(under: subpath, limit: 20_000) {
            guard let url = try? resolve(file),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attrs[.size] as? Int ?? 0) <= 1_000_000,
                  let data = try? Data(contentsOf: url), !data.prefix(8192).contains(0) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            for (i, line) in text.components(separatedBy: "\n").enumerated() {
                let match: Bool
                if let re {
                    match = re.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
                } else {
                    match = caseSensitive ? line.contains(query) : line.range(of: query, options: .caseInsensitive) != nil
                }
                if match {
                    hits.append(SearchHit(path: file, line: i + 1, text: String(line.prefix(300))))
                    if hits.count >= limit { return hits }
                }
            }
        }
        return hits
    }

    // MARK: Editing

    public enum EditResult: Sendable, Equatable { case created, modified }

    /// Replaces exactly one occurrence of `old` with `new`. An empty `old`
    /// creates a new file (which must not exist yet).
    @discardableResult
    public func applyEdit(path: String, old: String, new: String) throws -> EditResult {
        let url = try resolve(path)
        let fm = FileManager.default
        if old.isEmpty {
            guard !fm.fileExists(atPath: url.path) else {
                throw WorkspaceError("\(path) already exists; to change it, pass the exact text to replace as old_string")
            }
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(new.utf8).write(to: url, options: .atomic)
            return .created
        }
        let text = try readText(path)
        let count = text.components(separatedBy: old).count - 1
        guard count > 0 else { throw WorkspaceError("old_string was not found in \(path). Read the file again and copy the text exactly (without line numbers).") }
        guard count == 1 else { throw WorkspaceError("old_string matches \(count) places in \(path); include more surrounding lines so it is unique") }
        guard old != new else { throw WorkspaceError("old_string and new_string are identical") }
        let updated = text.replacingOccurrences(of: old, with: new)
        try Data(updated.utf8).write(to: url, options: .atomic)
        return .modified
    }

    // MARK: Commands

    public func runCommand(_ command: String, timeout: TimeInterval = 120) throws -> ProcessResult {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        return try ProcessRunner.run(URL(fileURLWithPath: "/bin/zsh"), arguments: ["-c", command],
                                     currentDirectory: root, environment: env, timeout: timeout)
    }
}
