import Foundation

/// A decoration shown next to a commit in the history graph.
public struct RefLabel: Sendable, Equatable, Hashable {
    public enum Kind: Sendable, Equatable, Hashable { case head, branch, remote, tag, checkpoint }
    public let kind: Kind
    public let name: String
}

public struct GraphCommit: Sendable, Equatable, Identifiable, Hashable {
    public let oid: String
    public let parents: [String]
    public let author: String
    public let date: Date
    public let subject: String
    public let refs: [RefLabel]
    public var id: String { oid }
    public var shortOid: String { String(oid.prefix(7)) }
    public var isMerge: Bool { parents.count > 1 }
}

/// One row of the laid-out graph. Lanes are columns; `color` values are
/// stable small integers the UI maps onto its palette.
public struct GraphRow: Sendable, Equatable {
    public struct Edge: Sendable, Equatable, Hashable {
        /// Lane at the top (for incoming) or bottom (for outgoing) of the row.
        public let lane: Int
        public let color: Int
    }
    public let commit: GraphCommit
    public let lane: Int
    public let color: Int
    /// Lanes that continue straight through this row, untouched by the commit.
    public let passThrough: [Edge]
    /// Lanes entering the commit's dot from above (its children).
    public let incoming: [Edge]
    /// Lanes leaving the dot downwards (its parents).
    public let outgoing: [Edge]
    /// Number of lane columns this row needs.
    public var width: Int {
        ([lane] + passThrough.map(\.lane) + incoming.map(\.lane) + outgoing.map(\.lane)).max().map { $0 + 1 } ?? 1
    }
}

/// Incremental, deterministic lane assignment.
///
/// Commits must arrive in an order where every child precedes its parents
/// (`git log --topo-order` guarantees this). State carries over between
/// `append` calls, so laying out page 2 never changes rows from page 1.
///
/// Algorithm: `lanes[i]` holds the commit id that lane i is waiting for.
/// A commit takes the leftmost lane waiting for it (or a free/new lane if it
/// is a branch tip); other lanes waiting for it merge into it and close. Its
/// first parent continues in its lane; each further parent reuses a lane
/// already waiting for that parent or opens the leftmost free lane.
public struct GraphLayout: Sendable {
    private var lanes: [String?] = []
    private var colors: [Int] = []
    private var nextColor = 0
    public private(set) var rows: [GraphRow] = []

    public init() {}

    private mutating func openLane(for oid: String) -> Int {
        let c = nextColor
        nextColor += 1
        if let free = lanes.firstIndex(where: { $0 == nil }) {
            lanes[free] = oid; colors[free] = c
            return free
        }
        lanes.append(oid); colors.append(c)
        return lanes.count - 1
    }

    @discardableResult
    public mutating func append(_ commits: [GraphCommit]) -> ArraySlice<GraphRow> {
        let start = rows.count
        for c in commits { rows.append(place(c)) }
        return rows[start...]
    }

    private mutating func place(_ commit: GraphCommit) -> GraphRow {
        let waiting = lanes.indices.filter { lanes[$0] == commit.oid }
        let lane: Int
        if let first = waiting.first { lane = first } else { lane = openLane(for: commit.oid) }
        let color = colors[lane]

        let incoming = waiting.map { GraphRow.Edge(lane: $0, color: colors[$0]) }
        // Lanes active before this row that are not involved with the commit.
        let through = lanes.indices.filter { lanes[$0] != nil && lanes[$0] != commit.oid && $0 != lane }

        // Close every lane that was waiting for this commit.
        for i in waiting { lanes[i] = nil }

        var outgoing: [GraphRow.Edge] = []
        if let firstParent = commit.parents.first {
            if commit.isMerge, let existing = lanes.firstIndex(where: { $0 == firstParent }), existing != lane {
                // A merge whose first parent already has a lane joins it right
                // away. A plain commit keeps its lane, so lanes converge at the
                // shared parent's row (the fork point), as in most graph UIs.
                outgoing.append(.init(lane: existing, color: colors[existing]))
            } else {
                lanes[lane] = firstParent
                outgoing.append(.init(lane: lane, color: color))
            }
            for p in commit.parents.dropFirst() {
                if let existing = lanes.firstIndex(where: { $0 == p }) {
                    outgoing.append(.init(lane: existing, color: colors[existing]))
                } else {
                    let l = openLane(for: p)
                    outgoing.append(.init(lane: l, color: colors[l]))
                }
            }
        }
        while let last = lanes.last, last == nil { lanes.removeLast(); colors.removeLast() }

        return GraphRow(commit: commit, lane: lane, color: color,
                        passThrough: through.map { .init(lane: $0, color: colors[$0]) },
                        incoming: incoming, outgoing: outgoing)
    }

    /// Lanes still open after the last row (edges continuing to unloaded commits).
    public var openLaneCount: Int { lanes.count }
}

public struct HistoryQuery: Sendable, Equatable {
    public var allBranches = true
    public var showCheckpoints = false
    public init(allBranches: Bool = true, showCheckpoints: Bool = false) {
        self.allBranches = allBranches; self.showCheckpoints = showCheckpoints
    }
}

public extension Git {
    static let historyFormat = "%H%x1f%P%x1f%an%x1f%at%x1f%D%x1f%s%x1e"

    /// One page of history in topological order (children before parents),
    /// which the lane layout requires. `--topo-order` is chosen over
    /// `--date-order` because it keeps a branch's commits together, giving
    /// fewer lane crossings.
    func history(_ query: HistoryQuery = HistoryQuery(), skip: Int = 0, limit: Int = 400) throws -> [GraphCommit] {
        guard headCommit() != nil || query.allBranches else { return [] }
        var args = ["log", "--topo-order", "--no-color", "--format=\(Self.historyFormat)",
                    "--skip=\(skip)", "-n", "\(limit)", "--decorate=full"]
        if query.showCheckpoints {
            // An explicit list replaces git's default decoration filter, which omits refs/kaimara/.
            args += ["refs/heads/", "refs/remotes/", "refs/tags/", "HEAD", "refs/kaimara/"].map { "--decorate-refs=\($0)" }
        } else {
            args.append("--decorate-refs-exclude=refs/kaimara/")
        }
        if query.allBranches {
            args += ["--branches", "--remotes", "--tags"]
            if headCommit() != nil { args.append("HEAD") }
            if query.showCheckpoints { args.append("--glob=refs/kaimara/*") }
        } else {
            args.append("HEAD")
        }
        let r = try runRaw(args)
        // An empty repository has nothing to log.
        if r.status != 0 {
            if r.stderrString.contains("does not have any commits") || r.stderrString.contains("bad default revision") { return [] }
            throw GitError(arguments: args, status: r.status, stderr: r.stderrString)
        }
        return Self.parseHistory(r.stdout)
    }

    static func parseHistory(_ data: Data) -> [GraphCommit] {
        data.split(separator: 0x1e).compactMap { rec -> GraphCommit? in
            var s = String(decoding: rec, as: UTF8.self)
            while s.first == "\n" { s.removeFirst() }
            let p = s.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard p.count == 6, p[0].count >= 7 else { return nil }
            return GraphCommit(oid: p[0], parents: p[1].split(separator: " ").map(String.init), author: p[2],
                               date: Date(timeIntervalSince1970: TimeInterval(p[3]) ?? 0),
                               subject: p[5], refs: parseDecorations(p[4]))
        }
    }

    /// Parses `%D` with `--decorate=full`, e.g.
    /// `HEAD -> refs/heads/main, refs/remotes/origin/main, tag: refs/tags/v1`.
    static func parseDecorations(_ d: String) -> [RefLabel] {
        var out: [RefLabel] = []
        for raw in d.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !raw.isEmpty {
            var item = raw
            if item.hasPrefix("HEAD -> ") {
                out.append(RefLabel(kind: .head, name: "HEAD"))
                item = String(item.dropFirst(8))
            } else if item == "HEAD" {
                out.append(RefLabel(kind: .head, name: "HEAD")); continue
            }
            if item.hasPrefix("tag: ") { item = String(item.dropFirst(5)) }
            if item.hasSuffix("/HEAD") { continue }   // e.g. refs/remotes/origin/HEAD
            if item.hasPrefix("refs/heads/") { out.append(RefLabel(kind: .branch, name: String(item.dropFirst(11)))) }
            else if item.hasPrefix("refs/remotes/") { out.append(RefLabel(kind: .remote, name: String(item.dropFirst(13)))) }
            else if item.hasPrefix("refs/tags/") { out.append(RefLabel(kind: .tag, name: String(item.dropFirst(10)))) }
            else if item.hasPrefix(CheckpointStore.refPrefix) { out.append(RefLabel(kind: .checkpoint, name: "#" + item.dropFirst(CheckpointStore.refPrefix.count))) }
            else if !item.hasSuffix("/HEAD") { out.append(RefLabel(kind: .branch, name: item)) }
        }
        return out
    }

    /// Commits whose message or author contains `text` (case-insensitive),
    /// or whose id starts with it. Results are a flat list, newest first.
    func searchHistory(_ text: String, limit: Int = 200) throws -> [GraphCommit] {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, headCommit() != nil else { return [] }
        let base = ["log", "--branches", "--remotes", "--tags", "HEAD", "--no-color", "--decorate=full",
                    "--decorate-refs-exclude=refs/kaimara/", "--format=\(Self.historyFormat)", "-n", "\(limit)", "-i", "-F"]
        var found: [String: GraphCommit] = [:]
        for c in Self.parseHistory(try runRaw(base + ["--grep=\(q)"]).stdout) { found[c.oid] = c }
        for c in Self.parseHistory(try runRaw(base + ["--author=\(q)"]).stdout) { found[c.oid] = c }
        if q.count >= 4, q.allSatisfy(\.isHexDigit),
           let r = try? runRaw(["log", "-1", "--no-color", "--decorate=full", "--format=\(Self.historyFormat)", q, "--"]), r.status == 0 {
            for c in Self.parseHistory(r.stdout) where c.oid.hasPrefix(q.lowercased()) { found[c.oid] = c }
        }
        return found.values.sorted { $0.date > $1.date }
    }

    struct CommitDetails: Sendable, Equatable {
        public let oid: String
        public let message: String
        public let author: String
        public let authorEmail: String
        public let date: Date
        public let parents: [String]
        public let files: [FileChange]
    }

    func commitDetails(_ oid: String) throws -> CommitDetails {
        let fmt = "%H%x1f%an%x1f%ae%x1f%at%x1f%P%x1f%B"
        let out = try run(["show", "-s", "--no-color", "--format=\(fmt)", oid])
        let p = out.split(separator: "\u{1f}", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
        guard p.count == 6 else { throw GitError(arguments: ["show", oid], status: 0, stderr: "unexpected output") }
        let parents = p[4].split(separator: " ").map(String.init)
        // Changes relative to the first parent (or the empty tree for a root commit).
        var args = ["diff-tree", "-r", "-z", "--no-renames", "--name-status", "--no-commit-id"]
        if parents.isEmpty { args += ["--root", oid] } else { args += [parents[0], oid] }
        let raw = try runRaw(args)
        let parts = raw.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var files: [FileChange] = []
        var i = 0
        while i + 1 < parts.count {
            if let s = FileChange.Status(rawValue: String(parts[i].prefix(1))) { files.append(FileChange(status: s, path: parts[i + 1])) }
            i += 2
        }
        return CommitDetails(oid: p[0], message: p[5].trimmingCharacters(in: .whitespacesAndNewlines), author: p[1],
                             authorEmail: p[2], date: Date(timeIntervalSince1970: TimeInterval(p[3]) ?? 0),
                             parents: parents, files: files)
    }

    /// Diff of one file in a commit, against its first parent.
    func commitDiff(_ oid: String, parent: String?, path: String) throws -> FileDiff? {
        var args = ["diff", "--no-color", "--no-ext-diff", "--no-renames"]
        if let parent { args += [parent, oid] } else {
            args = ["diff-tree", "-p", "--no-color", "--no-renames", "--root", "--no-commit-id", oid]
        }
        args += ["--", path]
        return DiffParser.parse(try run(args)).first
    }

    func createBranch(_ name: String, at oid: String) throws {
        try run(["branch", name, oid])
    }

    /// Checks out a commit with a detached HEAD.
    func checkoutDetached(_ oid: String) throws {
        try run(["switch", "-q", "--detach", oid])
    }
}
