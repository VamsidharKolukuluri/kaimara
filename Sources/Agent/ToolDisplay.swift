import Foundation
import Providers

/// How a tool call reads in the transcript, the way Claude Code's terminal
/// shows it:
///
///     ⏺ Bash(swift test)
///       ⎿  Test run with 12 tests passed
///          … +40 lines
///     ⏺ Update(Sources/App.swift)
///       ⎿  Updated Sources/App.swift with 2 additions and 1 removal
///
/// Covers Claude Code's tools and Kaimara's own (read_file, run_command…).
public struct ToolDisplay: Equatable, Sendable {
    /// "Bash", "Read", "Update", "Write", "Search", "Task", "Update Todos"…
    public var title: String
    /// What it acts on: the command, the file, the pattern…
    public var argument: String

    public struct DiffLine: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case context, added, removed }
        public var kind: Kind
        public var text: String
    }

    public struct Todo: Equatable, Sendable {
        public enum State: String, Equatable, Sendable { case pending, inProgress = "in_progress", completed }
        public var text: String
        public var state: State
    }

    public static func make(_ call: ToolCall, root: URL? = nil) -> ToolDisplay {
        let i = call.input
        func s(_ k: String) -> String? { i[k]?.stringValue }
        func path(_ k: String) -> String { relative(s(k) ?? "", root: root) }
        switch call.name {
        case "Bash", "run_command": return .init(title: "Bash", argument: oneLine(s("command") ?? ""))
        case "Read", "read_file":
            var a = call.name == "Read" ? path("file_path") : path("path")
            if let off = i["offset"]?.intValue ?? i["start_line"]?.intValue { a += ":\(off)" }
            return .init(title: "Read", argument: a)
        case "Edit", "MultiEdit", "propose_edit":
            let p = call.name == "propose_edit" ? path("path") : path("file_path")
            let creating = call.name == "propose_edit" && (s("old_string") ?? "").isEmpty
            return .init(title: creating ? "Write" : "Update", argument: p)
        case "Write": return .init(title: "Write", argument: path("file_path"))
        case "NotebookEdit": return .init(title: "Update Notebook", argument: path("notebook_path"))
        case "Glob": return .init(title: "Search", argument: "pattern: \"\(s("pattern") ?? "")\"" + (s("path").map { ", path: \"\(relative($0, root: root))\"" } ?? ""))
        case "Grep", "search_text":
            let q = s("pattern") ?? s("query") ?? ""
            return .init(title: "Search", argument: "pattern: \"\(q)\"" + (s("path").map { ", path: \"\(relative($0, root: root))\"" } ?? ""))
        case "LS", "list_files": return .init(title: "List", argument: path("path").isEmpty ? "." : path("path"))
        case "WebFetch": return .init(title: "Fetch", argument: s("url") ?? "")
        case "WebSearch": return .init(title: "Web Search", argument: "\"\(s("query") ?? "")\"")
        case "Task", "Agent": return .init(title: "Task", argument: s("description") ?? s("subagent_type") ?? "")
        case "TodoWrite": return .init(title: "Update Todos", argument: "")
        case "Skill": return .init(title: "Skill", argument: s("skill") ?? s("name") ?? "")
        case "ExitPlanMode": return .init(title: "Plan ready", argument: "")
        default:
            // MCP tools: mcp__server__tool → server - tool
            if call.name.hasPrefix("mcp__") {
                let parts = call.name.split(separator: "_", omittingEmptySubsequences: true)
                return .init(title: parts.dropFirst().joined(separator: " "), argument: "")
            }
            let first = i.objectValue?.values.compactMap(\.stringValue).first ?? ""
            return .init(title: call.name, argument: oneLine(first))
        }
    }

    /// The one-line summary after ⎿, and the output lines shown under it
    /// (the first few; `more` counts the rest).
    public static func result(_ call: ToolCall, _ output: ToolOutput, root: URL? = nil) -> (summary: String?, lines: [String], more: Int) {
        let text = output.content
        if output.isError {
            let l = lines(text)
            return ("Error: " + (l.first ?? ""), Array(l.dropFirst().prefix(3)), max(0, l.count - 4))
        }
        switch call.name {
        case "Bash", "run_command":
            var body = text
            // Kaimara's run_command: "exit status: N\noutput:\n…"
            if call.name == "run_command", let r = body.range(of: "output:\n") { body = String(body[r.upperBound...]) }
            let l = lines(body)
            if l.isEmpty || body == "(no output)" { return ("(No content)", [], 0) }
            return (nil, Array(l.prefix(4)), max(0, l.count - 4))
        case "Read", "read_file":
            let n = lines(text).count
            return ("Read \(n) line\(n == 1 ? "" : "s")", [], 0)
        case "Edit", "MultiEdit", "propose_edit", "Write":
            let d = diff(call) ?? []
            let a = d.filter { $0.kind == .added }.count, r = d.filter { $0.kind == .removed }.count
            let p = make(call, root: root).argument
            if make(call).title == "Write" { return ("Wrote \(a) line\(a == 1 ? "" : "s") to \(p)", [], 0) }
            return ("Updated \(p) with \(a) addition\(a == 1 ? "" : "s") and \(r) removal\(r == 1 ? "" : "s")", [], 0)
        case "Glob", "LS", "list_files":
            let n = lines(text).filter { !$0.hasPrefix("(") }.count
            return ("Found \(n) file\(n == 1 ? "" : "s")", [], 0)
        case "Grep", "search_text":
            let l = lines(text)
            if let first = l.first, first.hasPrefix("Found ") { return (first, [], 0) }
            return ("Found \(l.count) line\(l.count == 1 ? "" : "s")", [], 0)
        case "TodoWrite":
            return (nil, [], 0)
        case "WebFetch", "WebSearch":
            return ("Received \(byteCount(text))", [], 0)
        case "Task", "Agent":
            let l = lines(text)
            return ("Done" + (l.isEmpty ? "" : " (\(l.count) line\(l.count == 1 ? "" : "s") of findings)"), [], 0)
        default:
            let l = lines(text)
            return (l.first, Array(l.dropFirst().prefix(2)), max(0, l.count - 3))
        }
    }

    /// The change an edit makes, line by line (changed lines with a little context).
    public static func diff(_ call: ToolCall) -> [DiffLine]? {
        let i = call.input
        switch call.name {
        case "Edit", "propose_edit":
            return lineDiff(i["old_string"]?.stringValue ?? "", i["new_string"]?.stringValue ?? "")
        case "MultiEdit":
            return (i["edits"]?.arrayValue ?? []).flatMap {
                lineDiff($0["old_string"]?.stringValue ?? "", $0["new_string"]?.stringValue ?? "")
            }
        case "Write":
            return lines(i["content"]?.stringValue ?? "").map { DiffLine(kind: .added, text: $0) }
        default:
            return nil
        }
    }

    public static func todos(_ call: ToolCall) -> [Todo]? {
        guard call.name == "TodoWrite", let items = call.input["todos"]?.arrayValue else { return nil }
        return items.map { t in
            let state = Todo.State(rawValue: t["status"]?.stringValue ?? "") ?? .pending
            let text = state == .inProgress ? (t["activeForm"]?.stringValue ?? t["content"]?.stringValue ?? "") : (t["content"]?.stringValue ?? "")
            return Todo(text: text, state: state)
        }
    }

    // MARK: Helpers

    /// Lines of `old` and `new` compared (longest common subsequence), with
    /// up to `context` unchanged lines around each change.
    public static func lineDiff(_ old: String, _ new: String, context: Int = 2) -> [DiffLine] {
        let a = old.isEmpty ? [] : old.components(separatedBy: "\n")
        let b = new.isEmpty ? [] : new.components(separatedBy: "\n")
        guard a.count * b.count <= 250_000 else {
            return a.map { .init(kind: .removed, text: $0) } + b.map { .init(kind: .added, text: $0) }
        }
        var lcs = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for x in stride(from: a.count - 1, through: 0, by: -1) {
            for y in stride(from: b.count - 1, through: 0, by: -1) {
                lcs[x][y] = a[x] == b[y] ? lcs[x + 1][y + 1] + 1 : max(lcs[x + 1][y], lcs[x][y + 1])
            }
        }
        var all: [DiffLine] = []
        var x = 0, y = 0
        while x < a.count || y < b.count {
            if x < a.count, y < b.count, a[x] == b[y] { all.append(.init(kind: .context, text: a[x])); x += 1; y += 1 }
            // Removals before additions, as unified diffs show them.
            else if x < a.count, y == b.count || lcs[x + 1][y] >= lcs[x][y + 1] { all.append(.init(kind: .removed, text: a[x])); x += 1 }
            else { all.append(.init(kind: .added, text: b[y])); y += 1 }
        }
        // Keep context only near changes.
        let changed = all.indices.filter { all[$0].kind != .context }
        return all.indices.filter { i in all[i].kind != .context || changed.contains { abs($0 - i) <= context } }.map { all[$0] }
    }

    public static func lines(_ s: String) -> [String] {
        var l = s.components(separatedBy: "\n")
        while l.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { l.removeLast() }
        return l
    }

    static func oneLine(_ s: String) -> String {
        let first = s.components(separatedBy: "\n").first ?? s
        return first.count < s.count ? first + " …" : first
    }

    static func relative(_ p: String, root: URL?) -> String {
        guard let root, !p.isEmpty else { return p }
        let r = root.resolvingSymlinksInPath().path + "/"
        let full = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        if full.hasPrefix(r) { return String(full.dropFirst(r.count)) }
        if p.hasPrefix(root.path + "/") { return String(p.dropFirst(root.path.count + 1)) }
        return p
    }

    static func byteCount(_ s: String) -> String {
        let n = s.utf8.count
        return n < 1024 ? "\(n) bytes" : String(format: "%.1f KB", Double(n) / 1024)
    }
}
