import Foundation

public struct Branch: Sendable, Equatable, Identifiable, Hashable {
    public let name: String
    public let isCurrent: Bool
    public let upstream: String?
    public var id: String { name }
}

public struct Commit: Sendable, Equatable, Identifiable, Hashable {
    public let oid: String
    public let shortOid: String
    public let author: String
    public let date: Date
    public let subject: String
    public var id: String { oid }
}

/// High-level repository operations used by the Source Control panel.
public extension Git {
    func status() throws -> RepoStatus {
        let r = try runRaw(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"])
        guard r.status == 0 else { throw GitError(arguments: ["status"], status: r.status, stderr: r.stderrString) }
        return StatusParser.parse(r.stdout)
    }

    /// Diff for one path. `staged` compares HEAD (or the empty tree) with the
    /// index; otherwise the index is compared with the working tree. An
    /// untracked file is shown as a whole-file addition.
    func diff(path: String, staged: Bool, untracked: Bool = false, contextLines: Int = 3) throws -> FileDiff? {
        if untracked {
            // `--no-index` exits 1 when files differ, which is the normal case.
            let r = try runRaw(["diff", "--no-color", "--no-ext-diff", "-U\(contextLines)", "--no-index", "--", "/dev/null", path])
            guard r.status == 0 || r.status == 1 else { throw GitError(arguments: ["diff", "--no-index", path], status: r.status, stderr: r.stderrString) }
            return DiffParser.parse(r.stdoutString).first
        }
        var args = ["diff", "--no-color", "--no-ext-diff", "-U\(contextLines)"]
        if staged { args.append("--cached") }
        args += ["--", path]
        return DiffParser.parse(try run(args)).first
    }

    func stage(paths: [String]) throws {
        guard !paths.isEmpty else { return }
        try run(["add", "-A", "--"] + paths)
    }

    func unstage(paths: [String]) throws {
        guard !paths.isEmpty else { return }
        if headCommit() != nil {
            try run(["reset", "-q", "HEAD", "--"] + paths)
        } else {
            try run(["rm", "--cached", "-q", "-r", "--"] + paths)
        }
    }

    /// Stages one hunk of the unstaged diff by applying it to the index.
    func stage(hunk: Hunk, of file: FileDiff) throws {
        try run(["apply", "--cached", "--whitespace=nowarn", "-"], stdin: Data(file.patch(for: hunk).utf8))
    }

    /// Unstages one hunk of the staged diff by reverse-applying it to the index.
    func unstage(hunk: Hunk, of file: FileDiff) throws {
        try run(["apply", "--cached", "--reverse", "--whitespace=nowarn", "-"], stdin: Data(file.patch(for: hunk).utf8))
    }

    /// Reverts one hunk in the working tree (index untouched).
    func discard(hunk: Hunk, of file: FileDiff) throws {
        try run(["apply", "--reverse", "--whitespace=nowarn", "-"], stdin: Data(file.patch(for: hunk).utf8))
    }

    /// Commits the index. Returns the new commit id.
    @discardableResult
    func commit(message: String, allowEmpty: Bool = false) throws -> String {
        var args = ["commit", "-q", "-F", "-"]
        if allowEmpty { args.append("--allow-empty") }
        try run(args, stdin: Data(message.utf8))
        return try trimmed(["rev-parse", "HEAD"])
    }

    func branches() throws -> [Branch] {
        let out = try run(["for-each-ref", "--format=%(HEAD)%1f%(refname:short)%1f%(upstream:short)", "refs/heads"])
        var result = out.split(separator: "\n").compactMap { line -> Branch? in
            let p = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard p.count == 3 else { return nil }
            return Branch(name: p[1], isCurrent: p[0] == "*", upstream: p[2].isEmpty ? nil : p[2])
        }
        // On an unborn branch there are no refs yet; still report the current name.
        if result.isEmpty, let name = try? trimmed(["symbolic-ref", "--short", "HEAD"]) {
            result = [Branch(name: name, isCurrent: true, upstream: nil)]
        }
        return result
    }

    func currentBranch() -> String? {
        guard let r = try? runRaw(["symbolic-ref", "--short", "-q", "HEAD"]), r.status == 0 else { return nil }
        return r.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func switchBranch(_ name: String) throws {
        try run(["switch", "-q", name])
    }

    func createBranch(_ name: String, checkout: Bool = true) throws {
        if checkout { try run(["switch", "-q", "-c", name]) } else { try run(["branch", name]) }
    }

    func log(limit: Int = 50) throws -> [Commit] {
        guard headCommit() != nil else { return [] }
        let out = try run(["log", "-n", "\(limit)", "--format=%H%x1f%h%x1f%an%x1f%at%x1f%s%x1e"])
        return out.split(separator: "\u{1e}").compactMap { rec in
            let p = rec.trimmingCharacters(in: .newlines).split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard p.count == 5 else { return nil }
            return Commit(oid: p[0], shortOid: p[1], author: p[2],
                          date: Date(timeIntervalSince1970: TimeInterval(p[3]) ?? 0), subject: p[4])
        }
    }

    /// Files git would show in the tree: tracked plus untracked-but-not-ignored.
    func listFiles() throws -> [String] {
        let r = try runRaw(["ls-files", "-z", "--cached", "--others", "--exclude-standard"])
        guard r.status == 0 else { throw GitError(arguments: ["ls-files"], status: r.status, stderr: r.stderrString) }
        let all = r.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        // A path deleted in the worktree is still in the index; hide it.
        var seen = Set<String>()
        return all.filter { seen.insert($0).inserted && FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
    }
}
