import Foundation

public struct BranchStatus: Sendable, Equatable {
    public var head: String?          // nil when detached
    public var oid: String?           // nil on an unborn branch
    public var upstream: String?
    public var ahead = 0
    public var behind = 0
    public init() {}
}

public struct StatusEntry: Sendable, Equatable, Hashable {
    public enum Kind: Sendable, Equatable, Hashable { case ordinary, renamed, copied, unmerged, untracked, ignored }
    public let kind: Kind
    public let path: String
    public let originalPath: String?
    /// Porcelain X (index) and Y (worktree) codes; "." means unmodified.
    public let indexCode: Character
    public let worktreeCode: Character

    public var isStaged: Bool { kind != .untracked && kind != .ignored && kind != .unmerged && indexCode != "." }
    public var hasUnstagedChanges: Bool { kind == .untracked || kind == .unmerged || worktreeCode != "." }

    /// Single-letter badge for UI: the worktree state wins over the index state.
    public var badge: String {
        switch kind {
        case .untracked: return "?"
        case .ignored: return "!"
        case .unmerged: return "U"
        default:
            let c = worktreeCode != "." ? worktreeCode : indexCode
            return String(c)
        }
    }
}

public struct RepoStatus: Sendable, Equatable {
    public var branch = BranchStatus()
    public var entries: [StatusEntry] = []
    public init() {}
    public var staged: [StatusEntry] { entries.filter(\.isStaged) }
    public var unstaged: [StatusEntry] { entries.filter(\.hasUnstagedChanges) }
}

public enum StatusParser {
    /// Parses `git status --porcelain=v2 --branch -z` output.
    public static func parse(_ data: Data) -> RepoStatus {
        var status = RepoStatus()
        let fields = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        while i < fields.count {
            let line = fields[i]
            i += 1
            guard let first = line.first else { continue }
            switch first {
            case "#":
                let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count >= 3 else { continue }
                switch parts[1] {
                case "branch.oid": status.branch.oid = parts[2] == "(initial)" ? nil : parts[2]
                case "branch.head": status.branch.head = parts[2] == "(detached)" ? nil : parts[2]
                case "branch.upstream": status.branch.upstream = parts[2]
                case "branch.ab":
                    let ab = parts[2].split(separator: " ")
                    if ab.count == 2 {
                        status.branch.ahead = Int(ab[0].dropFirst()) ?? 0
                        status.branch.behind = Int(ab[1].dropFirst()) ?? 0
                    }
                default: break
                }
            case "1":
                let p = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false).map(String.init)
                guard p.count == 9 else { continue }
                let xy = Array(p[1])
                status.entries.append(StatusEntry(kind: .ordinary, path: p[8], originalPath: nil, indexCode: xy[0], worktreeCode: xy[1]))
            case "2":
                let p = line.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
                guard p.count == 10 else { continue }
                let xy = Array(p[1])
                let orig = i < fields.count ? fields[i] : nil
                i += 1
                let kind: StatusEntry.Kind = p[8].hasPrefix("C") ? .copied : .renamed
                status.entries.append(StatusEntry(kind: kind, path: p[9], originalPath: orig, indexCode: xy[0], worktreeCode: xy[1]))
            case "u":
                let p = line.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false).map(String.init)
                guard p.count == 11 else { continue }
                let xy = Array(p[1])
                status.entries.append(StatusEntry(kind: .unmerged, path: p[10], originalPath: nil, indexCode: xy[0], worktreeCode: xy[1]))
            case "?":
                status.entries.append(StatusEntry(kind: .untracked, path: String(line.dropFirst(2)), originalPath: nil, indexCode: "?", worktreeCode: "?"))
            case "!":
                status.entries.append(StatusEntry(kind: .ignored, path: String(line.dropFirst(2)), originalPath: nil, indexCode: "!", worktreeCode: "!"))
            default:
                continue
            }
        }
        return status
    }
}
