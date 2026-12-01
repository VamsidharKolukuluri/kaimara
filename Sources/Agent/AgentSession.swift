import Foundation
import GitKit
import Providers

/// Everything the UI needs to render a turn as it happens.
public enum AgentEvent: Sendable {
    case turnStarted(turn: Int, checkpoint: Checkpoint?)
    case textDelta(String)
    case toolCall(ToolCall)
    case toolResult(callID: String, output: ToolOutput)
    case usage(turn: Usage, session: UsageMeter)
    /// Changes made since the turn's checkpoint, for per-hunk review.
    case review(TurnReview)
    case error(String)
    /// Progress from an agent that runs itself (Claude Code), for display.
    case activity(ProviderActivity)
    case turnFinished(turn: Int)
}

/// The edits a turn made, relative to its checkpoint.
public struct TurnReview: Sendable, Equatable {
    public let turn: Int
    public let checkpoint: Checkpoint
    public var files: [FileDiff]
}

/// Token and cost totals per model for one session.
public struct UsageMeter: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public var usage = Usage()
        public var costUSD: Double?
    }
    public private(set) var byModel: [String: Line] = [:]

    public init() {}

    public mutating func add(_ usage: Usage, provider: String, model: String, prices: PriceTable) {
        let key = "\(provider)/\(model)"
        var line = byModel[key] ?? Line()
        line.usage = line.usage + usage
        if let c = prices.cost(of: usage, model: model) { line.costUSD = (line.costUSD ?? 0) + c }
        byModel[key] = line
    }

    public var totalTokens: Int { byModel.values.reduce(0) { $0 + $1.usage.inputTokens + $1.usage.outputTokens + $1.usage.cacheReadTokens + $1.usage.cacheWriteTokens } }
    public var totalCostUSD: Double { byModel.values.reduce(0) { $0 + ($1.costUSD ?? 0) } }
    /// True when some usage had no price, so the total is a lower bound.
    public var hasUnpricedUsage: Bool { byModel.values.contains { $0.costUSD == nil && ($0.usage.inputTokens + $0.usage.outputTokens) > 0 } }
}

/// How much the agent may do in a turn, as in the editor extensions:
/// `agent` edits files and runs commands (with approval); `plan` and `ask`
/// only read (no checkpoint is needed), `plan` ending in a step-by-step plan.
public enum AgentMode: String, CaseIterable, Sendable, Codable {
    case agent, plan, ask
    public var label: String { switch self { case .agent: "Agent"; case .plan: "Plan"; case .ask: "Ask" } }
    public var canEdit: Bool { self == .agent }
    /// Tools that only look.
    public static let readOnlyTools: Set<String> = ["list_files", "read_file", "search_text"]
}

/// A provider-agnostic agent conversation over one workspace.
///
/// Each `send` is one *turn*: the working tree is checkpointed first, the
/// model runs with the workspace tools until it stops calling them, and the
/// resulting changes are diffed against the checkpoint for review.
public actor AgentSession {
    public let workspace: Workspace
    public private(set) var provider: ChatProvider
    public private(set) var model: String
    public var tools: ToolRegistry
    public var approval: ApprovalHandler
    public var prices: PriceTable
    public var maxStepsPerTurn = 25
    public var maxTokens = 8192
    public private(set) var messages: [ChatMessage] = []
    public private(set) var meter = UsageMeter()
    public private(set) var turn = 0
    public private(set) var mode: AgentMode = .agent
    public func setMode(_ m: AgentMode) { mode = m }
    public let checkpoints: CheckpointStore?

    public init(workspace: Workspace, provider: ChatProvider, model: String, tools: ToolRegistry = ToolRegistry(),
                approval: ApprovalHandler, prices: PriceTable = .defaults, checkpoints: CheckpointStore? = nil) {
        self.workspace = workspace
        self.provider = provider
        self.model = model
        self.tools = tools
        self.approval = approval
        self.prices = prices
        self.checkpoints = checkpoints ?? workspace.git.map { CheckpointStore(git: $0) }
    }

    /// Switches provider/model mid-session. History is kept, minus opaque
    /// blocks that only the previous provider understands.
    public func setProvider(_ provider: ChatProvider, model: String) {
        if provider.providerID != self.provider.providerID {
            messages = messages.map { m in
                ChatMessage(role: m.role, content: m.content.filter { if case .opaque = $0 { return false }; return true })
            }
        }
        self.provider = provider
        self.model = model
    }

    public func setApproval(_ handler: ApprovalHandler) { approval = handler }
    public func setPrices(_ table: PriceTable) { prices = table }
    public func reset() { messages = []; turn = 0 }
    /// Resumes a saved conversation: its messages, and turn numbers continuing after them.
    public func restore(_ messages: [ChatMessage], turn: Int) { self.messages = messages; self.turn = turn }
    public var history: [ChatMessage] { messages }

    public var systemPrompt: String {
        """
        You are Kaimara's coding agent, working inside the user's project at \(workspace.root.path).
        Use the tools to inspect files before changing them. Make changes only with propose_edit, \
        using an exact, unique old_string copied from read_file output without the line-number prefix. \
        A <context> block before the user's message says which file, lines and tabs they are looking at \
        and what is uncommitted, plus <file> blocks for files the user @-mentioned; "this", "here" and \
        "the selection" refer to it. \
        Edits are applied immediately and the user reviews each hunk afterwards; the working tree was \
        checkpointed before this turn, so the user can rewind. run_command needs the user's approval; \
        prefer reading files over running commands. Keep replies short and concrete.\(modeNote)
        """
    }

    private var modeNote: String {
        switch mode {
        case .agent: ""
        case .plan: "\n\nPLAN MODE: do not change anything. Read what you need, then reply with a short, numbered plan of the changes (files, what changes, how to verify). The user will switch to Agent mode to carry it out."
        case .ask: "\n\nASK MODE: do not change anything. Answer the question, reading files as needed, and point to file paths and line numbers."
        }
    }

    /// The tools offered this turn: all of them, or only the ones that look.
    var offeredTools: [ToolSpec] {
        mode.canEdit ? tools.specs : tools.specs.filter { AgentMode.readOnlyTools.contains($0.name) }
    }

    /// Runs one turn. The stream finishes when the turn is complete.
    /// `context` (what the user is looking at) is sent before the words; the
    /// checkpoint label uses only the words.
    public nonisolated func send(_ prompt: String, context: EditorContext? = nil) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task { await self.runTurn(prompt, context: context, emit: { continuation.yield($0) }) ; continuation.finish() }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func runTurn(_ prompt: String, context: EditorContext? = nil, emit: @Sendable (AgentEvent) -> Void) async {
        turn += 1
        let thisTurn = turn
        var checkpoint: Checkpoint?
        if let checkpoints, mode.canEdit {
            do {
                let label = "Turn \(thisTurn): " + prompt.prefix(80)
                checkpoint = try checkpoints.create(label: String(label))
            } catch {
                emit(.error("Could not create a checkpoint, so the agent did not run: \(error)"))
                emit(.turnFinished(turn: thisTurn))
                return
            }
        }
        emit(.turnStarted(turn: thisTurn, checkpoint: checkpoint))
        messages.append(.user(context?.message(prompt) ?? prompt))

        do {
            try await loop(emit: emit)
        } catch is CancellationError {
            emit(.error("Stopped."))
        } catch {
            emit(.error(String(describing: error)))
        }

        if let checkpoint, let checkpoints {
            if let files = try? checkpoints.diffSince(checkpoint), !files.isEmpty {
                emit(.review(TurnReview(turn: thisTurn, checkpoint: checkpoint, files: files)))
            }
        }
        emit(.turnFinished(turn: thisTurn))
    }

    private func loop(emit: @Sendable (AgentEvent) -> Void) async throws {
        for _ in 0..<maxStepsPerTurn {
            try Task.checkCancellation()
            let request = ChatRequest(model: model, system: systemPrompt, messages: messages,
                                      tools: provider.executesToolsItself ? [] : offeredTools, maxTokens: maxTokens)
            var content: [ContentPart] = []
            var calls: [ToolCall] = []
            var stepUsage = Usage()

            func appendText(_ t: String) {
                if case .text(let existing)? = content.last { content[content.count - 1] = .text(existing + t) }
                else { content.append(.text(t)) }
            }

            do {
                for try await event in provider.stream(request) {
                    try Task.checkCancellation()
                    switch event {
                    case .textDelta(let t):
                        appendText(t); emit(.textDelta(t))
                    case .toolCall(let c):
                        content.append(.toolUse(c)); calls.append(c); emit(.toolCall(c))
                    case .externalToolResult(let r):
                        emit(.toolResult(callID: r.toolCallId, output: ToolOutput(r.content, isError: r.isError)))
                    case .opaque(let p, let b):
                        content.append(.opaque(provider: p, block: b))
                    case .usage(let u):
                        stepUsage = stepUsage + u
                    case .activity(let a):
                        emit(.activity(a))
                    case .session, .stop:
                        break
                    }
                }
            } catch {
                record(stepUsage, emit: emit)
                // Keep whatever text arrived so the transcript stays coherent.
                if !content.isEmpty && !provider.executesToolsItself {
                    messages.append(ChatMessage(role: .assistant, content: content.filter { if case .toolUse = $0 { return false }; return true }))
                }
                throw error
            }
            record(stepUsage, emit: emit)

            if provider.executesToolsItself {
                // The external agent ran its own loop; keep only its text.
                messages.append(ChatMessage(role: .assistant, content: [.text(content.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined())]))
                return
            }
            messages.append(ChatMessage(role: .assistant, content: content))
            if calls.isEmpty { return }

            var results: [ContentPart] = []
            for call in calls {
                try Task.checkCancellation()
                let output: ToolOutput
                if !mode.canEdit && !AgentMode.readOnlyTools.contains(call.name) {
                    output = ToolOutput("Error: \(call.name) is not available in \(mode.label) mode; only reading is allowed.", isError: true)
                } else if let tool = tools.tool(named: call.name) {
                    output = await tool.run(call, workspace: workspace, approval: approval)
                } else {
                    output = ToolOutput("Error: unknown tool \(call.name)", isError: true)
                }
                emit(.toolResult(callID: call.id, output: output))
                results.append(.toolResult(ToolResult(toolCallId: call.id, toolName: call.name, content: output.content, isError: output.isError)))
            }
            messages.append(ChatMessage(role: .user, content: results))
        }
        emit(.error("Stopped after \(maxStepsPerTurn) steps without finishing."))
    }

    private func record(_ usage: Usage, emit: @Sendable (AgentEvent) -> Void) {
        guard usage != Usage() else { return }
        meter.add(usage, provider: provider.providerID, model: model, prices: prices)
        emit(.usage(turn: usage, session: meter))
    }
}

public extension AgentSession {
    func setMaxSteps(_ n: Int) { maxStepsPerTurn = n }
}
