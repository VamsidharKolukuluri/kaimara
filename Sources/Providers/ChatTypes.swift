import Foundation

public enum ChatRole: String, Sendable, Codable { case user, assistant }

/// Provider-neutral conversation content.
public enum ContentPart: Sendable, Equatable, Codable {
    case text(String)
    case toolUse(ToolCall)
    case toolResult(ToolResult)
    /// A provider-specific block that must be sent back verbatim on the next
    /// request to the same provider (e.g. Anthropic `thinking` blocks with
    /// signatures). Other providers ignore it.
    case opaque(provider: String, block: JSONValue)
}

public struct ChatMessage: Sendable, Equatable, Codable {
    public var role: ChatRole
    public var content: [ContentPart]
    public init(role: ChatRole, content: [ContentPart]) { self.role = role; self.content = content }
    public static func user(_ text: String) -> ChatMessage { .init(role: .user, content: [.text(text)]) }
    public static func assistant(_ text: String) -> ChatMessage { .init(role: .assistant, content: [.text(text)]) }

    public var text: String {
        content.compactMap { if case .text(let t) = $0 { return t }; return nil }.joined()
    }
    public var toolCalls: [ToolCall] {
        content.compactMap { if case .toolUse(let c) = $0 { return c }; return nil }
    }
}

public struct ToolCall: Sendable, Equatable, Identifiable, Codable {
    public let id: String
    public let name: String
    public let input: JSONValue
    /// The provider's original representation of the call, replayed verbatim
    /// when it carries data we must echo back (Gemini thought signatures).
    public var raw: JSONValue?
    public init(id: String, name: String, input: JSONValue, raw: JSONValue? = nil) {
        self.id = id; self.name = name; self.input = input; self.raw = raw
    }
}

public struct ToolResult: Sendable, Equatable, Codable {
    public let toolCallId: String
    /// Name of the tool, needed by providers (Gemini) that match results by name.
    public let toolName: String
    public let content: String
    public let isError: Bool
    public init(toolCallId: String, toolName: String, content: String, isError: Bool = false) {
        self.toolCallId = toolCallId; self.toolName = toolName; self.content = content; self.isError = isError
    }
}

public struct ToolSpec: Sendable, Equatable {
    public let name: String
    public let description: String
    /// JSON Schema (object) for the input. Keep to the subset all providers
    /// accept: type/properties/required/description/enum/items.
    public let inputSchema: JSONValue
    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name; self.description = description; self.inputSchema = inputSchema
    }
}

public struct ChatRequest: Sendable {
    public var model: String
    public var system: String?
    public var messages: [ChatMessage]
    public var tools: [ToolSpec]
    public var maxTokens: Int
    public init(model: String, system: String? = nil, messages: [ChatMessage], tools: [ToolSpec] = [], maxTokens: Int = 8192) {
        self.model = model; self.system = system; self.messages = messages; self.tools = tools; self.maxTokens = maxTokens
    }
}

public struct Usage: Sendable, Equatable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int
    /// Cost reported by the provider itself (Claude Code reports this); when
    /// nil the cost is estimated from the price table.
    public var reportedCostUSD: Double?
    public init(inputTokens: Int = 0, outputTokens: Int = 0, cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0, reportedCostUSD: Double? = nil) {
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens; self.cacheWriteTokens = cacheWriteTokens
        self.reportedCostUSD = reportedCostUSD
    }
    public static func + (a: Usage, b: Usage) -> Usage {
        let cost: Double? = (a.reportedCostUSD == nil && b.reportedCostUSD == nil) ? nil : (a.reportedCostUSD ?? 0) + (b.reportedCostUSD ?? 0)
        return Usage(inputTokens: a.inputTokens + b.inputTokens, outputTokens: a.outputTokens + b.outputTokens,
                     cacheReadTokens: a.cacheReadTokens + b.cacheReadTokens, cacheWriteTokens: a.cacheWriteTokens + b.cacheWriteTokens,
                     reportedCostUSD: cost)
    }
}

public enum StopReason: String, Sendable, Equatable {
    case endTurn, toolUse, maxTokens, refusal, other
}

/// Events streamed by a provider for one model response.
public enum StreamEvent: Sendable, Equatable {
    case textDelta(String)
    /// A complete tool call (arguments fully received and parsed).
    case toolCall(ToolCall)
    /// A tool result produced by an agent that runs its own tools (Claude Code).
    case externalToolResult(ToolResult)
    /// An opaque block to keep in the assistant message (see `ContentPart.opaque`).
    case opaque(provider: String, block: JSONValue)
    case usage(Usage)
    /// Provider-side session identifier (Claude Code), for resuming.
    case session(id: String)
    /// What an agent that runs itself (Claude Code) is doing, for display.
    case activity(ProviderActivity)
    case stop(StopReason)
}

/// Progress from an agent that runs its own loop, shown like its terminal UI.
public enum ProviderActivity: Sendable, Equatable {
    /// Waiting on the model.
    case requesting
    /// Thinking, with Claude Code's running estimate of thinking tokens.
    case thinking(estimatedTokens: Int)
    /// Visible thinking text, when the model shares it.
    case thinkingText(String)
    /// Plan usage (Claude subscription windows).
    case rateLimit(RateLimit)
    /// The slash commands the agent offers (built-in, custom, skills).
    case commands([String])
    case model(String)
    /// A permission prompt was answered.
    case permission(toolUseID: String?, allowed: Bool)
    /// A tool call made by a subagent (Task) belongs under its parent call.
    case toolParent(toolUseID: String, parentID: String)
}

public struct RateLimit: Sendable, Equatable {
    /// e.g. "five_hour", "seven_day".
    public var window: String
    public var utilization: Double?
    public var resetsAt: Date?
    public var status: String
    public init(window: String, utilization: Double?, resetsAt: Date?, status: String) {
        self.window = window; self.utilization = utilization; self.resetsAt = resetsAt; self.status = status
    }
}

public enum ProviderError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case missingAPIKey(String)
    case http(status: Int, body: String)
    case api(String)
    case invalidResponse(String)
    case process(String)

    public var description: String {
        switch self {
        case .missingAPIKey(let p): return "No API key configured for \(p). Add one in Settings."
        case .http(let s, let b): return "HTTP \(s): \(b.prefix(500))"
        case .api(let m): return "Provider error: \(m)"
        case .invalidResponse(let m): return "Invalid response: \(m)"
        case .process(let m): return m
        }
    }
    public var errorDescription: String? { description }
}

/// A chat model backend. Implementations are stateless per request except
/// where noted (the Claude Code adapter keeps its CLI session id).
public protocol ChatProvider: Sendable {
    /// Stable identifier, e.g. "anthropic", used for pricing and opaque blocks.
    var providerID: String { get }
    /// True when the backend runs its own tool loop (Claude Code). The agent
    /// then only displays tool activity instead of executing tools.
    var executesToolsItself: Bool { get }
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error>
}

public extension ChatProvider {
    var executesToolsItself: Bool { false }
}
