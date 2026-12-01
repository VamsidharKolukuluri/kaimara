import Foundation

/// A question Claude Code asks before using a tool (write a file, run a
/// command…), answered by the host the way the terminal asks the user.
public struct PermissionRequest: Sendable, Equatable, Identifiable {
    public let id: String
    public let toolName: String
    public let input: JSONValue
    /// Short description from Claude Code (e.g. the file name).
    public let description: String?
    /// Ready-made "don't ask again" rules or modes Claude Code suggests.
    public let suggestions: [JSONValue]
    public let toolUseID: String?
    public init(id: String, toolName: String, input: JSONValue, description: String? = nil,
                suggestions: [JSONValue] = [], toolUseID: String? = nil) {
        self.id = id; self.toolName = toolName; self.input = input; self.description = description
        self.suggestions = suggestions; self.toolUseID = toolUseID
    }
}

public enum PermissionDecision: Sendable, Equatable {
    /// Allow; `remember` are suggestions to apply (e.g. accept edits for the session).
    case allow(remember: [JSONValue])
    /// Deny, telling Claude why or what to do instead.
    case deny(message: String)
}

/// Drives Claude Code the way the editor extensions do: one long-running
/// `claude -p --input-format stream-json --output-format stream-json`
/// process per conversation, messages written to its stdin, its events read
/// from stdout. Permission prompts come back to the host
/// (`--permission-prompt-tool stdio`), Esc interrupts the turn without ending
/// the session, and the permission mode changes in place. Claude Code runs
/// its own tools and edits files itself (`executesToolsItself`); Kaimara shows
/// the activity and still checkpoints and reviews each turn.
public final class ClaudeCodeProvider: ChatProvider, @unchecked Sendable {
    public let providerID = "claude-code"
    public var executesToolsItself: Bool { true }

    public let executable: URL
    public let workspace: URL
    public var extraArguments: [String]
    /// Answers permission prompts. Without one, anything that asks is denied.
    public var permissionHandler: (@Sendable (PermissionRequest) async -> PermissionDecision)?

    private let lock = NSLock()
    private var _sessionID: String?
    private var _permissionMode: String
    private var _appliedMode: String?
    private var _process: Process?
    private var _stdin: FileHandle?
    private var _lines: AsyncThrowingStream<String, Error>.Iterator?
    private var _stderr = ""
    /// The turn reading output now; the next one waits for it.
    private var _turn: Task<Void, Never>?

    public var sessionID: String? {
        get { lock.lock(); defer { lock.unlock() }; return _sessionID }
        set { lock.lock(); _sessionID = newValue; lock.unlock() }
    }

    /// `default` (ask before edits and commands, as in the terminal),
    /// `acceptEdits`, `plan` or `bypassPermissions`. Applied before the next message.
    public var permissionMode: String {
        get { lock.lock(); defer { lock.unlock() }; return _permissionMode }
        set { lock.lock(); _permissionMode = newValue; lock.unlock() }
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return _process?.isRunning == true }

    public init(executable: URL, workspace: URL, permissionMode: String = "default", extraArguments: [String] = []) {
        self.executable = executable; self.workspace = workspace
        self._permissionMode = permissionMode; self.extraArguments = extraArguments
    }

    public static func locate() -> URL? { locateExecutable("claude") }

    /// Arguments that start the session process.
    public func arguments(model: String, system: String?) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-prompt-tool", "stdio",
                    "--permission-mode", permissionMode]
        let model = model.trimmingCharacters(in: .whitespaces)
        if !model.isEmpty && model != "default" { args += ["--model", model] }
        if let system, !system.isEmpty { args += ["--append-system-prompt", system] }
        if let sessionID { args += ["--resume", sessionID] }
        return args + extraArguments
    }

    /// The JSON line that sends one user message.
    public static func userMessageLine(_ text: String) -> String {
        JSONValue.object(["type": .string("user"),
                          "message": .object(["role": .string("user"), "content": .string(text)])]).serialized()
    }

    /// The JSON line answering a permission prompt.
    public static func permissionResponseLine(requestID: String, input: JSONValue, decision: PermissionDecision) -> String {
        let body: JSONValue
        switch decision {
        case .allow(let remember):
            var o: [String: JSONValue] = ["behavior": .string("allow"), "updatedInput": input]
            if !remember.isEmpty { o["updatedPermissions"] = .array(remember) }
            body = .object(o)
        case .deny(let message):
            body = .object(["behavior": .string("deny"), "message": .string(message.isEmpty ? "The user declined." : message)])
        }
        return JSONValue.object(["type": .string("control_response"),
                                 "response": .object(["subtype": .string("success"), "request_id": .string(requestID),
                                                      "response": body])]).serialized()
    }

    static func controlRequestLine(_ subtype: String, _ extra: [String: JSONValue] = [:]) -> String {
        var req = extra
        req["subtype"] = .string(subtype)
        return JSONValue.object(["type": .string("control_request"), "request_id": .string(UUID().uuidString),
                                 "request": .object(req)]).serialized()
    }

    // MARK: Process

    private func ensureProcess(model: String, system: String?) throws {
        lock.lock()
        let running = _process?.isRunning == true
        lock.unlock()
        if running { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments(model: model, system: system)
        process.currentDirectoryURL = workspace
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env.merge(KaimaraProfile.cliEnvironment) { _, new in new }
        process.environment = env
        let inPipe = Pipe(), out = Pipe(), err = Pipe()
        process.standardInput = inPipe
        process.standardOutput = out
        process.standardError = err
        // Lines from stdout, shared across turns.
        let (stream, cont) = AsyncThrowingStream<String, Error>.makeStream()
        Task.detached {
            do { for try await line in out.fileHandleForReading.bytes.lines { cont.yield(line) } } catch {}
            cont.finish()
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            // Empty means the end: stop listening, or this fires in a tight loop.
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let self else { return }
            self.lock.lock()
            self._stderr = String((self._stderr + String(decoding: d, as: UTF8.self)).suffix(2000))
            self.lock.unlock()
        }
        try process.run()
        lock.lock()
        _process = process
        _stdin = inPipe.fileHandleForWriting
        _lines = stream.makeAsyncIterator()
        _appliedMode = _permissionMode
        lock.unlock()
        write(Self.controlRequestLine("initialize"))
    }

    private func write(_ line: String) {
        let h = lock.withLock { _stdin }
        try? h?.write(contentsOf: Data((line + "\n").utf8))
    }

    private func nextLine() async throws -> String? {
        guard var it = lock.withLock({ _lines }) else { return nil }
        let line = try await it.next()
        lock.withLock { _lines = it }
        return line
    }

    /// Ends the session process (a new one resumes the same session).
    public func shutdown() {
        lock.lock()
        let p = _process
        try? _stdin?.close()
        _process = nil; _stdin = nil; _lines = nil
        lock.unlock()
        if p?.isRunning == true { p?.terminate() }
    }

    /// Esc: stops the current turn; the session stays open.
    public func interrupt() {
        guard isRunning else { return }
        write(Self.controlRequestLine("interrupt"))
    }

    deinit { shutdown() }

    // MARK: Turns

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let prompt = request.messages.last { $0.role == .user }?.text ?? ""
        return AsyncThrowingStream { continuation in
            let stopped = Flag()
            // Detached and never cancelled: reading the shared output must not
            // be cut off mid-turn. A stop sets the flag; the turn then
            // interrupts Claude Code and reads on, quietly, to its result.
            let previous = lock.withLock { _turn }
            let turn = Task.detached { [weak self] in
                await previous?.value
                guard let self else { continuation.finish(); return }
                do {
                    try await self.runTurn(prompt: prompt, request: request, stopped: stopped) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            lock.withLock { _turn = turn }
            continuation.onTermination = { [weak self] reason in
                guard case .cancelled = reason, !stopped.isSet else { return }
                stopped.set()
                self?.interrupt()
            }
        }
    }

    private func runTurn(prompt: String, request: ChatRequest, stopped: Flag,
                         yield: (StreamEvent) -> Void) async throws {
        if stopped.isSet { return }
        try ensureProcess(model: request.model, system: request.system)
        // A mode change since the last message (Plan ↔ Agent).
        let (mode, applied) = lock.withLock { () -> (String, String?) in
            let m = _permissionMode, a = _appliedMode
            _appliedMode = m
            return (m, a)
        }
        if mode != applied { write(Self.controlRequestLine("set_permission_mode", ["mode": .string(mode)])) }
        write(Self.userMessageLine(prompt))
        var parser = ClaudeCodeStreamParser()
        while let line = try await nextLine() {
            if let req = Self.permissionRequest(in: line) {
                let decision = stopped.isSet ? .deny(message: "Interrupted.")
                    : await permissionHandler?(req) ?? .deny(message: "No one is here to approve this.")
                write(Self.permissionResponseLine(requestID: req.id, input: req.input, decision: decision))
                if !stopped.isSet {
                    if case .allow = decision { yield(.activity(.permission(toolUseID: req.toolUseID, allowed: true))) }
                    else { yield(.activity(.permission(toolUseID: req.toolUseID, allowed: false))) }
                }
                continue
            }
            let events = try parser.consume(line: line)
            if !stopped.isSet {
                for e in events {
                    if case .session(let id) = e { sessionID = id }
                    yield(e)
                }
            }
            if parser.sawResult { break }
        }
        if stopped.isSet { return }
        if !parser.sawResult {
            let (err, status) = lock.withLock { () -> (String, Int32?) in
                (_stderr, _process?.isRunning == false ? _process?.terminationStatus : nil)
            }
            shutdown()
            throw ProviderError.process("Claude Code stopped\(status.map { " (exit status \($0))" } ?? "") without finishing the turn. \(err.suffix(800))")
        }
        for e in try parser.finish() { yield(e) }
    }

    /// A `can_use_tool` control request, if `line` is one.
    public static func permissionRequest(in line: String) -> PermissionRequest? {
        guard line.contains("control_request"), let o = try? JSONValue.parse(line),
              o["type"]?.stringValue == "control_request",
              o["request"]?["subtype"]?.stringValue == "can_use_tool",
              let id = o["request_id"]?.stringValue else { return nil }
        let r = o["request"]
        return PermissionRequest(id: id, toolName: r?["tool_name"]?.stringValue ?? "tool",
                                 input: r?["input"] ?? .object([:]), description: r?["description"]?.stringValue,
                                 suggestions: r?["permission_suggestions"]?.arrayValue ?? [],
                                 toolUseID: r?["tool_use_id"]?.stringValue)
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
        // Events from a subagent (inside a Task call) carry their parent's id.
        let parent = event["parent_tool_use_id"]?.stringValue
        switch event["type"]?.stringValue {
        case "system":
            switch event["subtype"]?.stringValue {
            case "init":
                var out: [StreamEvent] = []
                if let id = event["session_id"]?.stringValue { out.append(.session(id: id)) }
                if let cmds = event["slash_commands"]?.arrayValue { out.append(.activity(.commands(cmds.compactMap(\.stringValue)))) }
                if let m = event["model"]?.stringValue { out.append(.activity(.model(m))) }
                return out
            case "status":
                return event["status"]?.stringValue == "requesting" ? [.activity(.requesting)] : []
            case "thinking_tokens":
                return [.activity(.thinking(estimatedTokens: event["estimated_tokens"]?.intValue ?? 0))]
            default:
                return []
            }
        case "rate_limit_event":
            let info = event["rate_limit_info"]
            let window = info?["rateLimitType"]?.stringValue ?? "five_hour"
            let util = info?["unifiedWindows"]?[window]?["utilization"]?.doubleValue ?? info?["utilization"]?.doubleValue
            let reset = (info?["resetsAt"]?.doubleValue).map { Date(timeIntervalSince1970: $0) }
            return [.activity(.rateLimit(RateLimit(window: window, utilization: util, resetsAt: reset,
                                                   status: info?["status"]?.stringValue ?? "allowed")))]
        case "stream_event":
            guard parent == nil else { return [] }
            let e = event["event"]
            switch e?["type"]?.stringValue {
            case "message_start": streamedMessageText = false
            case "content_block_start":
                if e?["content_block"]?["type"]?.stringValue == "thinking" { return [.activity(.thinking(estimatedTokens: 0))] }
            case "content_block_delta":
                let d = e?["delta"]
                if d?["type"]?.stringValue == "text_delta", let t = d?["text"]?.stringValue {
                    streamedMessageText = true
                    return [.textDelta(t)]
                }
                if d?["type"]?.stringValue == "thinking_delta", let t = d?["thinking"]?.stringValue, !t.isEmpty {
                    return [.activity(.thinkingText(t))]
                }
            default: break
            }
            return []
        case "assistant":
            var out: [StreamEvent] = []
            for block in event["message"]?["content"]?.arrayValue ?? [] {
                switch block["type"]?.stringValue {
                case "text":
                    if parent == nil, !streamedMessageText, let t = block["text"]?.stringValue { out.append(.textDelta(t)) }
                case "tool_use":
                    let id = block["id"]?.stringValue ?? UUID().uuidString
                    let name = block["name"]?.stringValue ?? "tool"
                    toolNames[id] = name
                    if let parent { out.append(.activity(.toolParent(toolUseID: id, parentID: parent))) }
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
            if parent == nil { streamedMessageText = false }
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

/// A one-way switch shared between threads.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
