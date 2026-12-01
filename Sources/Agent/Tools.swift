import Foundation
import GitKit
import Providers

/// A request for the user to approve a potentially dangerous action.
public struct ApprovalRequest: Sendable, Equatable, Identifiable {
    public let id: String          // the tool call id
    public let toolName: String
    public let summary: String     // e.g. the shell command
}

public protocol ApprovalHandler: Sendable {
    func approve(_ request: ApprovalRequest) async -> Bool
}

/// Fixed policy, for tests and headless use.
public struct AutoApproval: ApprovalHandler {
    public let allow: Bool
    public init(allow: Bool) { self.allow = allow }
    public func approve(_ request: ApprovalRequest) async -> Bool { allow }
}

public struct ToolOutput: Sendable, Equatable, Codable {
    public let content: String
    public let isError: Bool
    public init(_ content: String, isError: Bool = false) { self.content = content; self.isError = isError }
}

public protocol AgentTool: Sendable {
    var spec: ToolSpec { get }
    func run(_ call: ToolCall, workspace: Workspace, approval: ApprovalHandler) async -> ToolOutput
}

extension JSONValue {
    func string(_ key: String) -> String? { self[key]?.stringValue }
    func int(_ key: String) -> Int? { self[key]?.intValue }
    func bool(_ key: String) -> Bool? { self[key]?.boolValue }
}

private func schema(_ props: [String: JSONValue], required: [String]) -> JSONValue {
    ["type": "object", "properties": .object(props), "required": .array(required.map { .string($0) })]
}

private func errorOutput(_ error: Error) -> ToolOutput { ToolOutput("Error: \(error)", isError: true) }

public struct ListFilesTool: AgentTool {
    public init() {}
    public let spec = ToolSpec(
        name: "list_files",
        description: "List files in the workspace (respects .gitignore). Optionally limit to a subdirectory.",
        inputSchema: schema(["path": ["type": "string", "description": "Subdirectory relative to the workspace root. Omit for everything."]], required: []))

    public func run(_ call: ToolCall, workspace: Workspace, approval: ApprovalHandler) async -> ToolOutput {
        do {
            let limit = 500
            let files = try workspace.listFiles(under: call.input.string("path"), limit: limit + 1)
            if files.isEmpty { return ToolOutput("(no files)") }
            var text = files.prefix(limit).joined(separator: "\n")
            if files.count > limit { text += "\n... (more files not shown; narrow with path)" }
            return ToolOutput(text)
        } catch { return errorOutput(error) }
    }
}

public struct ReadFileTool: AgentTool {
    public init() {}
    public let spec = ToolSpec(
        name: "read_file",
        description: "Read a text file. Lines are prefixed with their line number and a tab; the prefix is not part of the file.",
        inputSchema: schema([
            "path": ["type": "string", "description": "File path relative to the workspace root."],
            "start_line": ["type": "integer", "description": "First line to return (1-based)."],
            "end_line": ["type": "integer", "description": "Last line to return (inclusive)."],
        ], required: ["path"]))

    public func run(_ call: ToolCall, workspace: Workspace, approval: ApprovalHandler) async -> ToolOutput {
        guard let path = call.input.string("path") else { return ToolOutput("Error: path is required", isError: true) }
        do {
            let text = try workspace.readNumbered(path, startLine: call.input.int("start_line"), endLine: call.input.int("end_line"))
            return ToolOutput(text.isEmpty ? "(empty file)" : text)
        } catch { return errorOutput(error) }
    }
}

public struct SearchTextTool: AgentTool {
    public init() {}
    public let spec = ToolSpec(
        name: "search_text",
        description: "Search file contents. Returns matching lines as path:line: text. Case-insensitive literal match unless regex is true.",
        inputSchema: schema([
            "query": ["type": "string", "description": "Text or regular expression to find."],
            "path": ["type": "string", "description": "Optional subdirectory to search."],
            "regex": ["type": "boolean", "description": "Treat query as a regular expression."],
        ], required: ["query"]))

    public func run(_ call: ToolCall, workspace: Workspace, approval: ApprovalHandler) async -> ToolOutput {
        guard let q = call.input.string("query") else { return ToolOutput("Error: query is required", isError: true) }
        do {
            let hits = try workspace.search(q, under: call.input.string("path"), regex: call.input.bool("regex") ?? false)
            if hits.isEmpty { return ToolOutput("No matches.") }
            return ToolOutput(hits.map { "\($0.path):\($0.line): \($0.text)" }.joined(separator: "\n"))
        } catch { return errorOutput(error) }
    }
}

public struct ProposeEditTool: AgentTool {
    public init() {}
    public let spec = ToolSpec(
        name: "propose_edit",
        description: """
        Edit a file by replacing one exact occurrence of old_string with new_string. old_string must match the file \
        exactly (whitespace included, no line-number prefixes) and be unique; include surrounding lines if needed. \
        To create a new file pass an empty old_string. The edit is applied to the working tree immediately; the \
        user reviews every hunk afterwards and may reject it.
        """,
        inputSchema: schema([
            "path": ["type": "string", "description": "File path relative to the workspace root."],
            "old_string": ["type": "string", "description": "Exact text to replace; empty to create a file."],
            "new_string": ["type": "string", "description": "Replacement text."],
        ], required: ["path", "old_string", "new_string"]))

    public func run(_ call: ToolCall, workspace: Workspace, approval: ApprovalHandler) async -> ToolOutput {
        guard let path = call.input.string("path"), let old = call.input.string("old_string"),
              let new = call.input.string("new_string") else {
            return ToolOutput("Error: path, old_string and new_string are required", isError: true)
        }
        do {
            switch try workspace.applyEdit(path: path, old: old, new: new) {
            case .created: return ToolOutput("Created \(path).")
            case .modified: return ToolOutput("Edited \(path).")
            }
        } catch { return errorOutput(error) }
    }
}

public struct RunCommandTool: AgentTool {
    public var timeout: TimeInterval
    public var runner: CommandRunner
    public init(timeout: TimeInterval = 120, runner: CommandRunner = PipeCommandRunner()) {
        self.timeout = timeout; self.runner = runner
    }
    public let spec = ToolSpec(
        name: "run_command",
        description: """
        Run a shell command (zsh) in the workspace root, e.g. to build or run tests. The user must approve each \
        command, and sees it run in Kaimara's terminal. Output (stdout and stderr together) is truncated.
        """,
        inputSchema: schema(["command": ["type": "string", "description": "The command line to run."]], required: ["command"]))

    public func run(_ call: ToolCall, workspace: Workspace, approval: ApprovalHandler) async -> ToolOutput {
        guard let command = call.input.string("command"), !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ToolOutput("Error: command is required", isError: true)
        }
        let ok = await approval.approve(ApprovalRequest(id: call.id, toolName: spec.name, summary: command))
        guard ok else { return ToolOutput("The user denied this command.", isError: true) }
        do {
            let r = try await runner.run(command, in: workspace.root, timeout: timeout)
            return ToolOutput(Self.format(r), isError: r.status != 0)
        } catch { return errorOutput(error) }
    }

    static func format(_ r: CommandResult) -> String {
        var text = "exit status: \(r.status)"
        if r.timedOut { text += " (timed out and was stopped)" } else if r.stopped { text += " (stopped by the user)" }
        text += "\n"
        let out = r.output.trimmingCharacters(in: .newlines)
        text += out.isEmpty ? "(no output)\n" : "output:\n" + truncate(out) + "\n"
        return text
    }

    static func truncate(_ s: String, limit: Int = 12_000) -> String {
        guard s.count > limit else { return s }
        return String(s.prefix(limit / 2)) + "\n... [\(s.count - limit) characters omitted] ...\n" + String(s.suffix(limit / 2))
    }
}

/// The tools offered to the model, by name.
public struct ToolRegistry: Sendable {
    public private(set) var tools: [String: AgentTool] = [:]
    public private(set) var order: [String] = []

    public init(_ tools: [AgentTool] = ToolRegistry.builtIn) {
        for t in tools { register(t) }
    }

    public static var builtIn: [AgentTool] {
        [ListFilesTool(), ReadFileTool(), SearchTextTool(), ProposeEditTool(), RunCommandTool()]
    }

    public mutating func register(_ tool: AgentTool) {
        if tools[tool.spec.name] == nil { order.append(tool.spec.name) }
        tools[tool.spec.name] = tool
    }

    public var specs: [ToolSpec] { order.compactMap { tools[$0]?.spec } }
    public func tool(named name: String) -> AgentTool? { tools[name] }
}
