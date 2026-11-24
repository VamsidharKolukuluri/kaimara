import Foundation

/// OpenAI-style Chat Completions (`POST {base}/chat/completions`). The base URL
/// makes it cover OpenAI, DeepSeek, OpenRouter, Ollama and LM Studio.
public struct OpenAICompatibleProvider: ChatProvider {
    public let providerID: String
    public var baseURL: URL
    public var apiKey: String?
    /// Ask for a final usage chunk (`stream_options.include_usage`). Some
    /// older local servers reject unknown fields; turn off for those.
    public var includeUsage: Bool
    public var extraHeaders: [String: String]
    public var transport: LineTransport

    public init(providerID: String = "openai", baseURL: URL, apiKey: String?, includeUsage: Bool = true,
                extraHeaders: [String: String] = [:], transport: LineTransport = URLSessionLineTransport()) {
        self.providerID = providerID; self.baseURL = baseURL; self.apiKey = apiKey
        self.includeUsage = includeUsage; self.extraHeaders = extraHeaders; self.transport = transport
    }

    public func makeURLRequest(_ request: ChatRequest) throws -> URLRequest {
        var headers = extraHeaders
        if let apiKey, !apiKey.isEmpty { headers["authorization"] = "Bearer \(apiKey)" }
        return try .jsonPOST(baseURL.appendingPathComponent("chat/completions"),
                             body: Self.body(for: request, includeUsage: includeUsage), headers: headers)
    }

    public static func body(for request: ChatRequest, includeUsage: Bool) -> JSONValue {
        var messages: [JSONValue] = []
        if let s = request.system, !s.isEmpty { messages.append(["role": "system", "content": .string(s)]) }
        for m in request.messages {
            switch m.role {
            case .user:
                // Tool results become separate `tool` messages; text stays a user message.
                for part in m.content {
                    if case .toolResult(let r) = part {
                        messages.append(["role": "tool", "tool_call_id": .string(r.toolCallId),
                                         "content": .string(r.isError ? "ERROR: " + r.content : r.content)])
                    }
                }
                let text = m.text
                if !text.isEmpty { messages.append(["role": "user", "content": .string(text)]) }
            case .assistant:
                var msg: [String: JSONValue] = ["role": "assistant"]
                let text = m.text
                msg["content"] = text.isEmpty ? .null : .string(text)
                let calls = m.toolCalls
                if !calls.isEmpty {
                    msg["tool_calls"] = .array(calls.map {
                        ["id": .string($0.id), "type": "function",
                         "function": ["name": .string($0.name), "arguments": .string($0.input.serialized())]]
                    })
                }
                messages.append(.object(msg))
            }
        }
        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "messages": .array(messages),
            "stream": true,
        ]
        if includeUsage { body["stream_options"] = ["include_usage": true] }
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map {
                ["type": "function", "function": ["name": .string($0.name), "description": .string($0.description), "parameters": $0.inputSchema]]
            })
        }
        return .object(body)
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let req = Result { try makeURLRequest(request) }
        return streamHTTP(transport: transport, makeRequest: { try req.get() }, parser: OpenAIStreamParser())
    }
}

public struct OpenAIStreamParser: StreamParser {
    private struct PartialCall { var id = ""; var name = ""; var arguments = "" }
    private var calls: [Int: PartialCall] = [:]
    private var finishReason: String?
    private var done = false
    private var flushed = false

    public init() {}

    public mutating func consume(line: String) throws -> [StreamEvent] {
        guard let data = sseData(line), !data.isEmpty else { return [] }
        if data == "[DONE]" { done = true; return try flush() }
        let chunk = try JSONValue.parse(data)
        if let err = chunk["error"] {
            throw ProviderError.api(err["message"]?.stringValue ?? err.serialized())
        }
        var out: [StreamEvent] = []
        if let choice = chunk["choices"]?[0] {
            let delta = choice["delta"]
            if let t = delta?["content"]?.stringValue, !t.isEmpty { out.append(.textDelta(t)) }
            for tc in delta?["tool_calls"]?.arrayValue ?? [] {
                let index = tc["index"]?.intValue ?? 0
                var p = calls[index] ?? PartialCall()
                if let id = tc["id"]?.stringValue, !id.isEmpty { p.id = id }
                if let n = tc["function"]?["name"]?.stringValue, !n.isEmpty { p.name += n }
                if let a = tc["function"]?["arguments"]?.stringValue { p.arguments += a }
                calls[index] = p
            }
            if let f = choice["finish_reason"]?.stringValue { finishReason = f }
        }
        if let u = chunk["usage"], u != .null {
            let cached = u["prompt_tokens_details"]?["cached_tokens"]?.intValue ?? 0
            out.append(.usage(Usage(inputTokens: (u["prompt_tokens"]?.intValue ?? 0) - cached,
                                    outputTokens: u["completion_tokens"]?.intValue ?? 0,
                                    cacheReadTokens: cached)))
        }
        return out
    }

    public mutating func finish() throws -> [StreamEvent] {
        if flushed { return [] }
        if finishReason == nil && calls.isEmpty && !done {
            throw ProviderError.invalidResponse("stream ended without a finish reason")
        }
        return try flush()
    }

    private mutating func flush() throws -> [StreamEvent] {
        guard !flushed else { return [] }
        flushed = true
        var out: [StreamEvent] = []
        for index in calls.keys.sorted() {
            let p = calls[index]!
            let input: JSONValue
            if p.arguments.trimmingCharacters(in: .whitespaces).isEmpty { input = .object([:]) } else {
                do { input = try JSONValue.parse(p.arguments) } catch {
                    throw ProviderError.invalidResponse("tool arguments for \(p.name) are not valid JSON")
                }
            }
            out.append(.toolCall(ToolCall(id: p.id.isEmpty ? "call_\(index)" : p.id, name: p.name, input: input)))
        }
        let reason: StopReason
        switch finishReason {
        case "tool_calls", "function_call": reason = .toolUse
        case "length": reason = .maxTokens
        case "content_filter": reason = .refusal
        default: reason = calls.isEmpty ? .endTurn : .toolUse
        }
        out.append(.stop(reason))
        return out
    }
}
