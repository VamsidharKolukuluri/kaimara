import Foundation

/// Google Gemini API (`models/{model}:streamGenerateContent?alt=sse`).
public struct GeminiProvider: ChatProvider {
    public let providerID = "gemini"
    public var baseURL: URL
    public var apiKey: String
    public var transport: LineTransport

    public init(apiKey: String, baseURL: URL = URL(string: "https://generativelanguage.googleapis.com")!, transport: LineTransport = URLSessionLineTransport()) {
        self.apiKey = apiKey; self.baseURL = baseURL; self.transport = transport
    }

    public func makeURLRequest(_ request: ChatRequest) throws -> URLRequest {
        guard !apiKey.isEmpty else { throw ProviderError.missingAPIKey("Gemini") }
        let path = "v1beta/models/\(request.model):streamGenerateContent"
        var comps = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "alt", value: "sse")]
        return try .jsonPOST(comps.url!, body: Self.body(for: request), headers: ["x-goog-api-key": apiKey])
    }

    public static func body(for request: ChatRequest) -> JSONValue {
        var contents: [JSONValue] = []
        for m in request.messages {
            var parts: [JSONValue] = []
            for part in m.content {
                switch part {
                case .text(let t): if !t.isEmpty { parts.append(["text": .string(t)]) }
                case .toolUse(let c):
                    // Replay the original part so thought signatures survive.
                    parts.append(c.raw ?? ["functionCall": ["name": .string(c.name), "args": c.input]])
                case .toolResult(let r):
                    let response: JSONValue = r.isError ? ["error": .string(r.content)] : ["content": .string(r.content)]
                    parts.append(["functionResponse": ["name": .string(r.toolName), "response": response]])
                case .opaque(let provider, let block):
                    if provider == "gemini" { parts.append(block) }
                }
            }
            guard !parts.isEmpty else { continue }
            contents.append(["role": .string(m.role == .user ? "user" : "model"), "parts": .array(parts)])
        }
        var body: [String: JSONValue] = [
            "contents": .array(contents),
            "generationConfig": ["maxOutputTokens": .number(Double(request.maxTokens))],
        ]
        if let s = request.system, !s.isEmpty { body["systemInstruction"] = ["parts": [["text": .string(s)]]] }
        if !request.tools.isEmpty {
            body["tools"] = [["functionDeclarations": .array(request.tools.map {
                ["name": .string($0.name), "description": .string($0.description), "parameters": $0.inputSchema]
            })]]
        }
        return .object(body)
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let req = Result { try makeURLRequest(request) }
        return streamHTTP(transport: transport, makeRequest: { try req.get() }, parser: GeminiStreamParser())
    }
}

public struct GeminiStreamParser: StreamParser {
    private var finishReason: String?
    private var usage: Usage?
    private var callCount = 0
    private var sawAny = false

    public init() {}

    public mutating func consume(line: String) throws -> [StreamEvent] {
        guard let data = sseData(line), !data.isEmpty else { return [] }
        let chunk = try JSONValue.parse(data)
        if let err = chunk["error"] {
            throw ProviderError.api(err["message"]?.stringValue ?? err.serialized())
        }
        sawAny = true
        var out: [StreamEvent] = []
        if let cand = chunk["candidates"]?[0] {
            for part in cand["content"]?["parts"]?.arrayValue ?? [] {
                if let fc = part["functionCall"] {
                    callCount += 1
                    let id = fc["id"]?.stringValue ?? "gemini-call-\(callCount)"
                    out.append(.toolCall(ToolCall(id: id, name: fc["name"]?.stringValue ?? "",
                                                  input: fc["args"] ?? .object([:]), raw: part)))
                } else if let t = part["text"]?.stringValue, part["thought"]?.boolValue != true, !t.isEmpty {
                    out.append(.textDelta(t))
                }
            }
            if let f = cand["finishReason"]?.stringValue { finishReason = f }
        }
        if let u = chunk["usageMetadata"] {
            // Usage metadata is cumulative; keep the latest and report once.
            let cached = u["cachedContentTokenCount"]?.intValue ?? 0
            usage = Usage(inputTokens: (u["promptTokenCount"]?.intValue ?? 0) - cached,
                          outputTokens: (u["candidatesTokenCount"]?.intValue ?? 0) + (u["thoughtsTokenCount"]?.intValue ?? 0),
                          cacheReadTokens: cached)
        }
        return out
    }

    public mutating func finish() throws -> [StreamEvent] {
        guard sawAny else { throw ProviderError.invalidResponse("empty Gemini stream") }
        var out: [StreamEvent] = []
        if let usage { out.append(.usage(usage)) }
        let reason: StopReason
        if callCount > 0 { reason = .toolUse }
        else {
            switch finishReason {
            case "MAX_TOKENS": reason = .maxTokens
            case "SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII": reason = .refusal
            default: reason = .endTurn
            }
        }
        out.append(.stop(reason))
        return out
    }
}
