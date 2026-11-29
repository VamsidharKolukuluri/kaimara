import Foundation

/// Drives the Claude Code CLI (`claude -p --output-format stream-json`) in the
/// workspace directory. Claude Code runs its own tool loop and edits files
/// itself, so this provider reports `executesToolsItself` and the agent only
/// displays its tool activity. Checkpoints and review still apply: the turn
/// is snapshotted before the CLI starts and its edits are diffed afterwards.
public final class ClaudeCodeProvider: ChatProvider, @unchecked Sendable {
    public let providerID = "claude-code"
    public var executesToolsItself: Bool { true }

    public let executable: URL
    public let workspace: URL
    /// Passed as `--permission-mode`. `acceptEdits` lets it edit files
    /// without prompting (there is no TTY to prompt on); other tools such as
    /// Bash are denied unless allowed via `extraArguments`.
    public var permissionMode: String
    public var extraArguments: [String]

    private let lock = NSLock()
    private var _sessionID: String?
    public var sessionID: String? {
        get { lock.lock(); defer { lock.unlock() }; return _sessionID }
        set { lock.lock(); _sessionID = newValue; lock.unlock() }
    }

    public init(executable: URL, workspace: URL, permissionMode: String = "acceptEdits", extraArguments: [String] = []) {
        self.executable = executable; self.workspace = workspace
        self.permissionMode = permissionMode; self.extraArguments = extraArguments
    }

    public static func locate() -> URL? { locateExecutable("claude") }

    /// Command-line arguments for one turn.
    public func arguments(for request: ChatRequest) -> [String] {
        let prompt = request.messages.last { $0.role == .user }?.text ?? ""
        var args = ["-p", prompt, "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                    "--permission-mode", permissionMode]
        let model = request.model.trimmingCharacters(in: .whitespaces)
        if !model.isEmpty && model != "default" { args += ["--model", model] }
        if let s = request.system, !s.isEmpty { args += ["--append-system-prompt", s] }
        if let sessionID { args += ["--resume", sessionID] }
        return args + extraArguments
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let args = arguments(for: request)
        return AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = executable
            process.arguments = args
            process.currentDirectoryURL = workspace
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            env.merge(CairnProfile.cliEnvironment) { _, new in new }
            process.environment = env
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice

            let task = Task { [weak self] in
                var parser = ClaudeCodeStreamParser()
                do {
                    try process.run()
                    for try await line in out.fileHandleForReading.bytes.lines {
                        for e in try parser.consume(line: line) {
                            if case .session(let id) = e { self?.sessionID = id }
                            continuation.yield(e)
                        }
                    }
                    process.waitUntilExit()
                    let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    if !parser.sawResult {
                        throw ProviderError.process("claude exited with status \(process.terminationStatus) without a result. \(stderr.prefix(800))")
                    }
                    for e in try parser.finish() { continuation.yield(e) }
                    continuation.finish()
                } catch {
                    if process.isRunning { process.terminate() }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                if process.isRunning { process.terminate() }
            }
        }
    }
}

/// Maps Claude Code `stream-json` events to `StreamEvent`s.
///
/// With `--include-partial-messages`, text arrives as `stream_event` deltas
/// and again inside the complete `assistant` message; the complete copy is
/// only used when no deltas were seen for that message.
public struct ClaudeCodeStreamParser: StreamParser {
    private var toolNames: [String: String] = [:]
    private var streamedMessageText = false
    public private(set) var sawResult = false
    private var resultIsError = false
    private var resultText = ""

    public init() {}

    public mutating func consume(line: String) throws -> [StreamEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), let event = try? JSONValue.parse(trimmed) else { return [] }
        switch event["type"]?.stringValue {
        case "system":
            if event["subtype"]?.stringValue == "init", let id = event["session_id"]?.stringValue { return [.session(id: id)] }
            return []
        case "stream_event":
            let e = event["event"]
            switch e?["type"]?.stringValue {
            case "message_start": streamedMessageText = false
            case "content_block_delta":
                if e?["delta"]?["type"]?.stringValue == "text_delta", let t = e?["delta"]?["text"]?.stringValue {
                    streamedMessageText = true
                    return [.textDelta(t)]
                }
            default: break
            }
            return []
        case "assistant":
            var out: [StreamEvent] = []
            for block in event["message"]?["content"]?.arrayValue ?? [] {
                switch block["type"]?.stringValue {
                case "text":
                    if !streamedMessageText, let t = block["text"]?.stringValue { out.append(.textDelta(t)) }
                case "tool_use":
                    let id = block["id"]?.stringValue ?? UUID().uuidString
                    let name = block["name"]?.stringValue ?? "tool"
                    toolNames[id] = name
                    out.append(.toolCall(ToolCall(id: id, name: name, input: block["input"] ?? .object([:]))))
                default: break
                }
            }
            return out
        case "user":
            var out: [StreamEvent] = []
            for block in event["message"]?["content"]?.arrayValue ?? [] where block["type"]?.stringValue == "tool_result" {
                let id = block["tool_use_id"]?.stringValue ?? ""
                out.append(.externalToolResult(ToolResult(toolCallId: id, toolName: toolNames[id] ?? "tool",
                                                          content: Self.text(of: block["content"]),
                                                          isError: block["is_error"]?.boolValue ?? false)))
            }
            // A new assistant message follows tool results.
            streamedMessageText = false
            return out
        case "result":
            sawResult = true
            resultIsError = event["is_error"]?.boolValue ?? (event["subtype"]?.stringValue != "success")
            resultText = event["result"]?.stringValue ?? event["subtype"]?.stringValue ?? ""
            let u = event["usage"]
            let usage = Usage(inputTokens: u?["input_tokens"]?.intValue ?? 0,
                              outputTokens: u?["output_tokens"]?.intValue ?? 0,
                              cacheReadTokens: u?["cache_read_input_tokens"]?.intValue ?? 0,
                              cacheWriteTokens: u?["cache_creation_input_tokens"]?.intValue ?? 0,
                              reportedCostUSD: event["total_cost_usd"]?.doubleValue)
            return [.usage(usage)]
        default:
            return []
        }
    }

    public mutating func finish() throws -> [StreamEvent] {
        guard sawResult else { throw ProviderError.invalidResponse("Claude Code produced no result event") }
        if resultIsError { throw ProviderError.api("Claude Code: \(resultText)") }
        return [.stop(.endTurn)]
    }

    static func text(of content: JSONValue?) -> String {
        switch content {
        case .string(let s)?: return s
        case .array(let items)?:
            return items.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
        case let v?: return v.serialized()
        case nil: return ""
        }
    }
}

/// Finds an executable on PATH or in common install locations.
public func locateExecutable(_ name: String) -> URL? {
    var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
    dirs += ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin",
             NSHomeDirectory() + "/.claude/local", "/usr/bin", "/bin"]
    for d in dirs {
        let p = (d as NSString).appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: p) { return URL(fileURLWithPath: p) }
    }
    return nil
}
