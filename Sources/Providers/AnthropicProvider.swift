import Foundation

/// Anthropic Messages API (`POST /v1/messages`, `stream: true`).
public struct AnthropicProvider: ChatProvider {
    public let providerID = "anthropic"
    public var baseURL: URL
    public var apiKey: String
    public var transport: LineTransport

    public init(apiKey: String, baseURL: URL = URL(string: "https://api.anthropic.com")!, transport: LineTransport = URLSessionLineTransport()) {
        self.apiKey = apiKey; self.baseURL = baseURL; self.transport = transport
    }

    public func makeURLRequest(_ request: ChatRequest) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw ProviderError.missingAPIKey("Anthropic") }
        return try .jsonPOST(baseURL.appendingPathComponent("v1/messages"), body: Self.body(for: request), headers: [
            "x-api-key": apiKey,
            "anthropic-version": "2023-06-01",
        ])
    }

    public static func body(for request: ChatRequest) -> JSONValue {
        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "max_tokens": .number(Double(request.maxTokens)),
            "stream": true,
            "messages": .array(request.messages.compactMap(encode)),
        ]
        if let system = request.system, !system.isEmpty { body["system"] = .string(system) }
        if !request.tools.isEmpty {
            body["tools"] = .array(request.tools.map {
                ["name": .string($0.name), "description": .string($0.description), "input_schema": $0.inputSchema]
            })
        }
        return .object(body)
    }

    static func encode(_ message: ChatMessage) -> JSONValue? {
        var blocks: [JSONValue] = []
        for part in message.content {
            switch part {
            case .text(let t):
                if !t.isEmpty { blocks.append(["type": "text", "text": .string(t)]) }
            case .toolUse(let c):
                blocks.append(["type": "tool_use", "id": .string(c.id), "name": .string(c.name), "input": c.input])
            case .toolResult(let r):
                blocks.append(["type": "tool_result", "tool_use_id": .string(r.toolCallId),
                               "content": .string(r.content), "is_error": .bool(r.isError)])
            case .opaque(let provider, let block):
                if provider == "anthropic" { blocks.append(block) }
            }
        }
        guard !blocks.isEmpty else { return nil }
        return ["role": .string(message.role.rawValue), "content": .array(blocks)]
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let req = Result { try makeURLRequest(request) }
        return streamHTTP(transport: transport, makeRequest: { try req.get() }, parser: AnthropicStreamParser())
    }
}

/// Parses Anthropic's SSE event stream.
public struct AnthropicStreamParser: StreamParser {
    private enum Block {
        case text
        case toolUse(id: String, name: String, json: String)
        case thinking(text: String, signature: String)
        case other(JSONValue)
    }
    private var blocks: [Int: Block] = [:]
    private var stopReason: StopReason = .endTurn
    private var stopped = false

    public init() {}

    public mutating func consume(line: String) throws -> [StreamEvent] {
        guard let data = sseData(line), !data.isEmpty else { return [] }
        let event = try JSONValue.parse(data)
        guard let type = event["type"]?.stringValue else { return [] }
        switch type {
        case "message_start":
            let u = event["message"]?["usage"]
            return [.usage(Usage(inputTokens: u?["input_tokens"]?.intValue ?? 0,
                                 cacheReadTokens: u?["cache_read_input_tokens"]?.intValue ?? 0,
                                 cacheWriteTokens: u?["cache_creation_input_tokens"]?.intValue ?? 0))]
        case "content_block_start":
            guard let index = event["index"]?.intValue, let block = event["content_block"] else { return [] }
            switch block["type"]?.stringValue {
            case "text":
                blocks[index] = .text
                if let t = block["text"]?.stringValue, !t.isEmpty { return [.textDelta(t)] }
            case "tool_use":
                blocks[index] = .toolUse(id: block["id"]?.stringValue ?? "", name: block["name"]?.stringValue ?? "", json: "")
            case "thinking":
                blocks[index] = .thinking(text: block["thinking"]?.stringValue ?? "", signature: block["signature"]?.stringValue ?? "")
            default:
                blocks[index] = .other(block)
            }
            return []
        case "content_block_delta":
            guard let index = event["index"]?.intValue, let delta = event["delta"] else { return [] }
            switch (delta["type"]?.stringValue, blocks[index]) {
            case ("text_delta", _):
                return [.textDelta(delta["text"]?.stringValue ?? "")]
            case ("input_json_delta", .toolUse(let id, let name, let json)?):
                blocks[index] = .toolUse(id: id, name: name, json: json + (delta["partial_json"]?.stringValue ?? ""))
            case ("thinking_delta", .thinking(let text, let sig)?):
                blocks[index] = .thinking(text: text + (delta["thinking"]?.stringValue ?? ""), signature: sig)
            case ("signature_delta", .thinking(let text, let sig)?):
                blocks[index] = .thinking(text: text, signature: sig + (delta["signature"]?.stringValue ?? ""))
            default: break
            }
            return []
        case "content_block_stop":
            guard let index = event["index"]?.intValue, let block = blocks.removeValue(forKey: index) else { return [] }
            switch block {
            case .text: return []
            case .toolUse(let id, let name, let json):
                let input: JSONValue
                if json.trimmingCharacters(in: .whitespaces).isEmpty { input = .object([:]) } else {
                    do { input = try JSONValue.parse(json) } catch {
                        throw ProviderError.invalidResponse("tool input for \(name) is not valid JSON")
                    }
                }
                return [.toolCall(ToolCall(id: id, name: name, input: input))]
            case .thinking(let text, let sig):
                // Thinking blocks must be replayed unchanged in later requests.
                return [.opaque(provider: "anthropic", block: ["type": "thinking", "thinking": .string(text), "signature": .string(sig)])]
            case .other(let raw):
                if raw["type"]?.stringValue == "redacted_thinking" { return [.opaque(provider: "anthropic", block: raw)] }
                return []
            }
        case "message_delta":
            var out: [StreamEvent] = []
            if let r = event["delta"]?["stop_reason"]?.stringValue { stopReason = Self.map(r) }
            if let o = event["usage"]?["output_tokens"]?.intValue { out.append(.usage(Usage(outputTokens: o))) }
            return out
        case "message_stop":
            stopped = true
            return [.stop(stopReason)]
        case "error":
            let msg = event["error"]?["message"]?.stringValue ?? "unknown error"
            let kind = event["error"]?["type"]?.stringValue ?? "error"
            throw ProviderError.api("\(kind): \(msg)")
        default:
            return [] // ping and future event types
        }
    }

    public mutating func finish() throws -> [StreamEvent] {
        if stopped { return [] }
        throw ProviderError.invalidResponse("stream ended before message_stop")
    }

    static func map(_ r: String) -> StopReason {
        switch r {
        case "end_turn", "stop_sequence": return .endTurn
        case "tool_use": return .toolUse
        case "max_tokens": return .maxTokens
        case "refusal": return .refusal
        default: return .other
        }
    }
}
