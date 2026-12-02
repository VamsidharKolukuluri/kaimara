import Foundation

/// A snapshot of the working tree stored as a commit on a hidden ref.
public struct Checkpoint: Sendable, Equatable, Identifiable, Hashable {
    public let number: Int
    public let oid: String       // commit id
    public let tree: String      // tree id of the working-tree snapshot
    public let label: String
    public let date: Date
    /// HEAD at the time of the snapshot (nil on an unborn branch).
    public let head: String?
    /// Tree of the user's index at the time of the snapshot (nil if it could
    /// not be written, e.g. during a merge conflict).
    public let indexTree: String?
    public var id: Int { number }
    public var ref: String { CheckpointStore.refPrefix + String(number) }
}

public struct FileChange: Sendable, Equatable, Hashable {
    public enum Status: String, Sendable { case added = "A", modified = "M", deleted = "D", typeChanged = "T" }
    public let status: Status
    public let path: String
}

/// Git-backed checkpoints of the working tree.
///
/// Snapshots are written through a *temporary* index (`GIT_INDEX_FILE`), so the
/// user's index, HEAD, branches and stash are never modified. Each snapshot is a
/// commit under `refs/kaimara/checkpoints/<n>`; refs keep the objects alive
/// across `git gc`. Untracked files are included; ignored files are not (and
/// are never touched by a rewind).
public struct CheckpointStore: Sendable {
    public static let refPrefix = "refs/kaimara/checkpoints/"
    public let git: Git

    public init(git: Git) { self.git = git }

    private static let identity = [
        "GIT_AUTHOR_NAME": "Kaimara", "GIT_AUTHOR_EMAIL": "kaimara@localhost",
        "GIT_COMMITTER_NAME": "Kaimara", "GIT_COMMITTER_EMAIL": "kaimara@localhost",
    ]

    // MARK: Snapshots

    /// Runs `body` with `GIT_INDEX_FILE` pointing at a throwaway index,
    /// optionally seeded from the real index (for its stat cache).
    func withTemporaryIndex<T>(seedFromRealIndex: Bool, _ body: ([String: String]) throws -> T) throws -> T {
        let gitDir = try git.gitDirectory()
        let tmp = gitDir.appendingPathComponent("kaimara-\(UUID().uuidString).index")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: tmp) }
        let realIndex = gitDir.appendingPathComponent("index")
        if seedFromRealIndex, fm.fileExists(atPath: realIndex.path) {
            try fm.copyItem(at: realIndex, to: tmp)
        }
        return try body(["GIT_INDEX_FILE": tmp.path])
    }

    /// Tree id for the current working tree (tracked + untracked, minus ignored).
    public func snapshotTree() throws -> String {
        try withTemporaryIndex(seedFromRealIndex: true) { env in
            try git.run(["add", "-A", "--", "."], env: env)
            return try git.trimmed(["write-tree"], env: env)
        }
    }

    /// Tree id of the user's index, computed on a copy so the real index file
    /// is not rewritten.
    func indexTree() -> String? {
        try? withTemporaryIndex(seedFromRealIndex: true) { env in
            try git.trimmed(["write-tree"], env: env)
        }
    }

    /// Snapshots the working tree as a new checkpoint.
    @discardableResult
    public func create(label: String) throws -> Checkpoint {
        let tree = try snapshotTree()
        let head = git.headCommit()
        let idx = indexTree()
        let existing = try list()
        let number = (existing.last?.number ?? 0) + 1
        let subject = label.replacingOccurrences(of: "\n", with: " ").prefix(200)
        var message = "\(subject.isEmpty ? "Checkpoint \(number)" : String(subject))\n\n"
        if let head { message += "Kaimara-Head: \(head)\n" }
        if let idx { message += "Kaimara-Index-Tree: \(idx)\n" }
        var args = ["commit-tree", tree]
        if let parent = existing.last?.oid { args += ["-p", parent] }
        let oid = try git.run(args, stdin: Data(message.utf8), env: Self.identity)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = Self.refPrefix + String(number)
        // The empty old-value makes creation fail if the ref already exists.
        try git.run(["update-ref", "-m", "kaimara checkpoint", ref, oid, ""])
        return Checkpoint(number: number, oid: oid, tree: tree, label: String(subject), date: Date(),
                          head: head, indexTree: idx)
    }

    /// Where checkpoints were kept when the app was called Cairn.
    static let cairnRefPrefix = "refs/cairn/checkpoints/"

    /// Brings checkpoints made under the old name across, keeping their numbers. One whose
    /// number is already taken here stays where it was (kept by git, just not listed).
    private func adoptCairnCheckpoints() {
        guard let out = try? git.run(["for-each-ref", "--format=%(refname) %(objectname)", Self.cairnRefPrefix]), !out.isEmpty else { return }
        for line in out.split(separator: "\n") {
            let p = line.split(separator: " ")
            guard p.count == 2, let n = Int(p[0].dropFirst(Self.cairnRefPrefix.count)) else { continue }
            // An all-zero old value makes update-ref refuse when the new ref already exists.
            guard (try? git.run(["update-ref", Self.refPrefix + String(n), String(p[1]), String(repeating: "0", count: p[1].count)])) != nil else { continue }
            _ = try? git.run(["update-ref", "-d", String(p[0])])
        }
    }

    /// All checkpoints, oldest first.
    public func list() throws -> [Checkpoint] {
        let fmt = "%(refname)%1f%(objectname)%1f%(tree)%1f%(creatordate:unix)%1f%(contents:subject)%1f%(contents:body)%1e"
        adoptCairnCheckpoints()
        let out = try git.run(["for-each-ref", "--format=\(fmt)", Self.refPrefix])
        var result: [Checkpoint] = []
        for rec in out.split(separator: "\u{1e}") {
            let p = rec.trimmingCharacters(in: .newlines).split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard p.count == 6, let n = Int(p[0].dropFirst(Self.refPrefix.count)) else { continue }
            var head: String?, idx: String?
            for line in p[5].split(separator: "\n") {
                // Checkpoints made when the app was called Cairn carry its name in these lines.
                for name in ["Kaimara", "Cairn"] {
                    if line.hasPrefix("\(name)-Head: ") { head = String(line.dropFirst("\(name)-Head: ".count)) }
                    if line.hasPrefix("\(name)-Index-Tree: ") { idx = String(line.dropFirst("\(name)-Index-Tree: ".count)) }
                }
            }
            result.append(Checkpoint(number: n, oid: p[1], tree: p[2], label: p[4],
                                     date: Date(timeIntervalSince1970: TimeInterval(p[3]) ?? 0),
                                     head: head, indexTree: idx))
        }
        return result.sorted { $0.number < $1.number }
    }

    // MARK: Comparing

    /// Name-status changes between two trees.
    func changes(from a: String, to b: String) throws -> [FileChange] {
        let out = try git.runRaw(["diff-tree", "-r", "-z", "--no-renames", "--name-status", a, b])
        guard out.status == 0 else { throw GitError(arguments: ["diff-tree"], status: out.status, stderr: out.stderrString) }
        let parts = out.stdout.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        var result: [FileChange] = []
        var i = 0
        while i + 1 < parts.count {
            if let s = FileChange.Status(rawValue: String(parts[i].prefix(1))) {
                result.append(FileChange(status: s, path: parts[i + 1]))
            }
            i += 2
        }
        return result
    }

    /// Files that differ between `checkpoint` and the current working tree.
    public func changesSince(_ checkpoint: Checkpoint) throws -> [FileChange] {
        try changes(from: checkpoint.tree, to: snapshotTree())
    }

    /// Unified diffs between `checkpoint` and the current working tree,
    /// optionally limited to `paths`.
    public func diffSince(_ checkpoint: Checkpoint, paths: [String] = [], contextLines: Int = 3) throws -> [FileDiff] {
        let current = try snapshotTree()
        var args = ["diff", "--no-color", "--no-ext-diff", "--no-renames", "-U\(contextLines)", checkpoint.tree, current]
        if !paths.isEmpty { args += ["--"] + paths }
        return DiffParser.parse(try git.run(args))
    }

    /// File contents as stored in a checkpoint, or nil if absent there.
    public func contents(of path: String, in checkpoint: Checkpoint) -> Data? {
        guard let r = try? git.runRaw(["cat-file", "blob", "\(checkpoint.tree):\(path)"]), r.status == 0 else { return nil }
        return r.stdout
    }

    // MARK: Rewind

    /// Restores the working tree to `checkpoint`.
    ///
    /// First snapshots the current state as a new checkpoint (returned), so a
    /// rewind can itself be undone. Only paths that differ are written or
    /// deleted; the index, HEAD and ignored files are left alone.
    @discardableResult
    public func rewind(to checkpoint: Checkpoint) throws -> Checkpoint {
        let safety = try create(label: "Before rewind to #\(checkpoint.number)")
        let diff = try changes(from: safety.tree, to: checkpoint.tree)
        let toWrite = diff.filter { $0.status != .deleted }.map(\.path)
        let toDelete = diff.filter { $0.status == .deleted }.map(\.path)

        let fm = FileManager.default
        for path in toDelete {
            let url = git.root.appendingPathComponent(path)
            try? fm.removeItem(at: url)
            pruneEmptyDirectories(from: url.deletingLastPathComponent())
        }
        if !toWrite.isEmpty {
            try withTemporaryIndex(seedFromRealIndex: false) { env in
                try git.run(["read-tree", checkpoint.tree], env: env)
                // A path that is now a directory but was a file (or vice versa)
                // must be cleared before checkout-index can write it.
                for path in toWrite {
                    var isDir: ObjCBool = false
                    let url = git.root.appendingPathComponent(path)
                    if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                        try? fm.removeItem(at: url)
                    }
                }
                let stdin = Data(toWrite.joined(separator: "\0").utf8) + Data([0])
                try git.run(["checkout-index", "-f", "-z", "--stdin"], stdin: stdin, env: env)
            }
        }
        return safety
    }

    private func pruneEmptyDirectories(from dir: URL) {
        let fm = FileManager.default
        var d = dir.standardizedFileURL
        let root = git.root.standardizedFileURL.path
        while d.path.hasPrefix(root), d.path != root {
            guard let items = try? fm.contentsOfDirectory(atPath: d.path), items.isEmpty else { break }
            try? fm.removeItem(at: d)
            d = d.deletingLastPathComponent()
        }
    }

    /// Deletes every checkpoint ref (objects become unreachable and are
    /// collected by a later `git gc`).
    public func deleteAll() throws {
        for c in try list() { try git.run(["update-ref", "-d", c.ref]) }
    }
}
