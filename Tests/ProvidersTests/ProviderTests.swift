import Foundation
import Testing
@testable import Providers

@Suite struct AnthropicTests {
    @Test func requestEncoding() throws {
        let p = AnthropicProvider(apiKey: "sk-test")
        let r = try p.makeURLRequest(sampleRequest)
        #expect(r.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(r.value(forHTTPHeaderField: "x-api-key") == "sk-test")
        #expect(r.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        let b = try bodyJSON(r)
        #expect(b["model"] == "test-model")
        #expect(b["stream"] == true)
        #expect(b["max_tokens"] == 1024)
        #expect(b["system"] == "You are terse.")
        #expect(b["tools"]?[0]?["input_schema"]?["type"] == "object")
        let msgs = try #require(b["messages"]?.arrayValue)
        #expect(msgs.count == 3)
        // Thinking block replayed first and verbatim, then text, then tool_use.
        #expect(msgs[1]["content"]?[0]?["type"] == "thinking")
        #expect(msgs[1]["content"]?[0]?["signature"] == "sig")
        #expect(msgs[1]["content"]?[2]?["type"] == "tool_use")
        #expect(msgs[1]["content"]?[2]?["input"]?["path"] == "a.txt")
        #expect(msgs[2]["content"]?[0]?["type"] == "tool_result")
        #expect(msgs[2]["content"]?[0]?["tool_use_id"] == "t1")
    }

    @Test func missingKey() {
        #expect(throws: ProviderError.missingAPIKey("Anthropic")) {
            try AnthropicProvider(apiKey: "").makeURLRequest(sampleRequest)
        }
    }

    @Test func parsesToolUseStream() throws {
        let events = try parseAll(AnthropicStreamParser(), try Fixture.lines("anthropic-tool-use.sse"))
        #expect(events.text == "Let me look at the file.")
        let call = try #require(events.toolCalls.first)
        #expect(call.id == "toolu_01T1x1fJ34qAmk2tNTrN7Up6")
        #expect(call.name == "read_file")
        #expect(call.input == ["path": "src/main.swift"])
        #expect(events.stop == .toolUse)
        let u = events.totalUsage
        #expect(u.inputTokens == 472 && u.outputTokens == 89 && u.cacheReadTokens == 120)
        // The thinking block is surfaced as an opaque block with its signature.
        let opaque = events.compactMap { if case .opaque(_, let b) = $0 { return b }; return nil }
        #expect(opaque.first?["signature"]?.stringValue?.hasPrefix("EqQB") == true)
        // Order: opaque thinking before text before tool call.
        let kinds = events.map { e -> String in
            switch e { case .opaque: "o"; case .textDelta: "t"; case .toolCall: "c"; default: "" }
        }.joined()
        #expect(kinds == "ottc")
    }

    @Test func errorEventThrows() {
        #expect(throws: ProviderError.api("overloaded_error: Overloaded")) {
            try parseAll(AnthropicStreamParser(), try Fixture.lines("anthropic-error.sse"))
        }
    }

    @Test func truncatedStreamThrows() throws {
        let lines = try Fixture.lines("anthropic-tool-use.sse").prefix(10)
        #expect(throws: ProviderError.self) { try parseAll(AnthropicStreamParser(), Array(lines)) }
    }

    @Test func endToEndThroughTransport() async throws {
        let t = FixtureTransport(lines: try Fixture.lines("anthropic-tool-use.sse"))
        let p = AnthropicProvider(apiKey: "k", transport: t)
        let events = try await collect(p.stream(sampleRequest))
        #expect(events.toolCalls.count == 1)
        #expect(t.requests.count == 1)
    }
}

@Suite struct OpenAICompatibleTests {
    @Test func requestEncoding() throws {
        let p = OpenAICompatibleProvider(baseURL: URL(string: "https://api.deepseek.com/v1")!, apiKey: "k1")
        let r = try p.makeURLRequest(sampleRequest)
        #expect(r.url?.absoluteString == "https://api.deepseek.com/v1/chat/completions")
        #expect(r.value(forHTTPHeaderField: "authorization") == "Bearer k1")
        let b = try bodyJSON(r)
        let msgs = try #require(b["messages"]?.arrayValue)
        #expect(msgs.map { $0["role"]?.stringValue ?? "" } == ["system", "user", "assistant", "tool"])
        #expect(msgs[2]["tool_calls"]?[0]?["function"]?["arguments"] == "{\"path\":\"a.txt\"}")
        #expect(msgs[2]["content"] == "Reading.")
        #expect(msgs[3]["tool_call_id"] == "t1" && msgs[3]["content"] == "hello")
        #expect(b["stream_options"]?["include_usage"] == true)
        #expect(b["tools"]?[0]?["type"] == "function")
        #expect(b["tools"]?[0]?["function"]?["parameters"]?["required"]?[0] == "path")
        // Opaque blocks from other providers never leak into the request.
        #expect(!b.serialized().contains("signature"))
    }

    @Test func localServerWithoutKey() throws {
        let p = OpenAICompatibleProvider(providerID: "ollama", baseURL: URL(string: "http://localhost:11434/v1")!, apiKey: nil, includeUsage: false)
        let r = try p.makeURLRequest(ChatRequest(model: "llama3.2", messages: [.user("hi")]))
        #expect(r.value(forHTTPHeaderField: "authorization") == nil)
        let b = try bodyJSON(r)
        #expect(b["stream_options"] == nil && b["tools"] == nil)
    }

    @Test func parsesParallelToolCalls() throws {
        let events = try parseAll(OpenAIStreamParser(), try Fixture.lines("openai-tool-calls.sse"))
        #expect(events.text == "Checking both files.")
        #expect(events.toolCalls.map(\.id) == ["call_abc", "call_def"])
        #expect(events.toolCalls[0].input == ["path": "a.txt"])
        #expect(events.toolCalls[1].input == .object([:]))
        #expect(events.stop == .toolUse)
        #expect(events.totalUsage.inputTokens == 200 && events.totalUsage.cacheReadTokens == 100)
        #expect(events.totalUsage.outputTokens == 42)
    }

    @Test func parsesPlainTextWithoutUsage() throws {
        let events = try parseAll(OpenAIStreamParser(), try Fixture.lines("openai-text-ollama.sse"))
        #expect(events.text == "Hello there!")
        #expect(events.stop == .endTurn)
        #expect(events.toolCalls.isEmpty)
    }

    @Test func errorChunk() {
        #expect(throws: ProviderError.api("Rate limit")) {
            try parseAll(OpenAIStreamParser(), ["data: {\"error\":{\"message\":\"Rate limit\"}}"])
        }
    }

    @Test func badToolArguments() {
        let lines = [
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"x\",\"arguments\":\"{bad\"}}]},\"finish_reason\":\"tool_calls\"}]}",
            "data: [DONE]",
        ]
        #expect(throws: ProviderError.self) { try parseAll(OpenAIStreamParser(), lines) }
    }
}

@Suite struct GeminiTests {
    @Test func requestEncoding() throws {
        let p = GeminiProvider(apiKey: "g-key")
        let r = try p.makeURLRequest(ChatRequest(model: "gemini-2.5-flash", system: sampleRequest.system,
                                                 messages: sampleRequest.messages, tools: sampleRequest.tools))
        #expect(r.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
        #expect(r.value(forHTTPHeaderField: "x-goog-api-key") == "g-key")
        #expect(r.url?.absoluteString.contains("g-key") == false, "key must not be in the URL")
        let b = try bodyJSON(r)
        #expect(b["systemInstruction"]?["parts"]?[0]?["text"] == "You are terse.")
        let contents = try #require(b["contents"]?.arrayValue)
        #expect(contents.map { $0["role"]?.stringValue ?? "" } == ["user", "model", "user"])
        #expect(contents[1]["parts"]?[1]?["functionCall"]?["name"] == "read_file")
        #expect(contents[2]["parts"]?[0]?["functionResponse"]?["name"] == "read_file")
        #expect(contents[2]["parts"]?[0]?["functionResponse"]?["response"]?["content"] == "hello")
        #expect(b["tools"]?[0]?["functionDeclarations"]?[0]?["name"] == "read_file")
    }

    @Test func parsesFunctionCallAndReplaysSignature() throws {
        let events = try parseAll(GeminiStreamParser(), try Fixture.lines("gemini-function-call.sse"))
        #expect(events.text == "I'll search for it.")
        let call = try #require(events.toolCalls.first)
        #expect(call.name == "search_text" && call.input == ["query": "TODO"])
        #expect(events.stop == .toolUse)
        #expect(events.totalUsage.inputTokens == 210 && events.totalUsage.outputTokens == 58)
        // Replaying the call sends the original part including thoughtSignature.
        let body = GeminiProvider.body(for: ChatRequest(model: "m", messages: [
            ChatMessage(role: .assistant, content: [.toolUse(call)]),
        ]))
        #expect(body["contents"]?[0]?["parts"]?[0]?["thoughtSignature"] == "CiIBVKhc7oDfK2Mq")
    }

    @Test func skipsThoughtParts() throws {
        let events = try parseAll(GeminiStreamParser(), try Fixture.lines("gemini-text.sse"))
        #expect(events.text == "The answer is 42.")
        #expect(events.stop == .endTurn)
    }

    @Test func emptyStreamThrows() {
        #expect(throws: ProviderError.self) { try parseAll(GeminiStreamParser(), [""]) }
    }
}

@Suite struct ClaudeCodeTests {
    @Test func parsesRecordedLiveOutput() throws {
        // Recorded from one real `claude -p "Reply with exactly: OK"` run
        // (paths and environment details removed).
        let events = try parseAll(ClaudeCodeStreamParser(), try Fixture.lines("claude-code-ok.jsonl"))
        #expect(events.text == "OK", "partial deltas and the full message must not double the text")
        #expect(events.contains(.session(id: "f2f697d4-9ae2-4a20-93fb-3700b9667d06")))
        #expect(events.stop == .endTurn)
        let u = events.totalUsage
        #expect(u.outputTokens == 4)
        #expect(u.reportedCostUSD != nil)
    }

    @Test func parsesToolActivity() throws {
        let events = try parseAll(ClaudeCodeStreamParser(), try Fixture.lines("claude-code-tools.jsonl"))
        #expect(events.text == "Reading the file first.Done.")
        #expect(events.toolCalls.map(\.name) == ["Read", "Edit"])
        let results = events.compactMap { if case .externalToolResult(let r) = $0 { return r }; return nil }
        #expect(results.count == 2)
        #expect(results[0].toolName == "Read" && results[0].content.contains("hello"))
        #expect(results[1].content == "The file /tmp/demo/a.txt has been updated.")
        #expect(events.totalUsage.reportedCostUSD == 0.0421)
    }

    @Test func errorResultThrows() {
        #expect(throws: ProviderError.self) { try parseAll(ClaudeCodeStreamParser(), try Fixture.lines("claude-code-error.jsonl")) }
    }

    @Test func argumentsIncludeResumeAfterFirstTurn() {
        let p = ClaudeCodeProvider(executable: URL(fileURLWithPath: "/usr/bin/false"), workspace: URL(fileURLWithPath: "/tmp"))
        let req = ChatRequest(model: "default", messages: [.user("first"), .assistant("ok"), .user("second")])
        var args = p.arguments(for: req)
        #expect(args[0] == "-p" && args[1] == "second")
        #expect(args.contains("stream-json") && !args.contains("--resume") && !args.contains("--model"))
        p.sessionID = "abc"
        args = p.arguments(for: ChatRequest(model: "sonnet", messages: [.user("x")]))
        #expect(args.contains("--resume") && args.contains("abc") && args.contains("sonnet"))
    }

    @Test func processFailureSurfacesError() async throws {
        // `/usr/bin/false` exits immediately with no output.
        let p = ClaudeCodeProvider(executable: URL(fileURLWithPath: "/usr/bin/false"), workspace: URL(fileURLWithPath: "/tmp"))
        await #expect(throws: ProviderError.self) {
            _ = try await collect(p.stream(ChatRequest(model: "default", messages: [.user("hi")])))
        }
    }
}

@Suite struct PricingTests {
    @Test func prefixMatchingAndCost() throws {
        let t = PriceTable.defaults
        #expect(t.price(for: "claude-opus-5-5")?.inputPerMTok == 4)
        #expect(t.price(for: "claude-opus-5")?.inputPerMTok == 5)
        #expect(t.price(for: "gpt-4o-mini-2024-07-18")?.inputPerMTok == 0.15)
        #expect(t.price(for: "llama3.2") == nil)
        let cost = try #require(t.cost(of: Usage(inputTokens: 1_000_000, outputTokens: 100_000), model: "claude-sonnet-5-5"))
        #expect(abs(cost - 3.0) < 1e-9)
        #expect(t.cost(of: Usage(inputTokens: 10), model: "unknown-model") == nil)
        #expect(t.cost(of: Usage(inputTokens: 10, reportedCostUSD: 0.5), model: "unknown") == 0.5)
    }

    @Test func roundTripsThroughJSON() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prices-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try PriceTable.defaults.save(to: url)
        #expect(try PriceTable.load(from: url) == PriceTable.defaults)
    }

    @Test func usageAddition() {
        let a = Usage(inputTokens: 1, outputTokens: 2), b = Usage(inputTokens: 3, outputTokens: 4, reportedCostUSD: 0.1)
        let s = a + b
        #expect(s.inputTokens == 4 && s.outputTokens == 6 && s.reportedCostUSD == 0.1)
        #expect((a + a).reportedCostUSD == nil)
    }
}

@Suite struct JSONValueTests {
    @Test func roundTrip() throws {
        let v: JSONValue = ["a": [1, 2.5, "x", true, .null], "b": ["c": "d"]]
        #expect(try JSONValue.parse(v.serialized()) == v)
        #expect(v.serialized() == "{\"a\":[1,2.5,\"x\",true,null],\"b\":{\"c\":\"d\"}}")
    }
}

@Suite struct SecretStoreTests {
    @Test func inMemory() throws {
        let s = InMemorySecretStore()
        try s.setSecret("v", for: "a")
        #expect(s.secret(for: "a") == "v")
        try s.setSecret(nil, for: "a")
        #expect(s.secret(for: "a") == nil)
    }

    /// Touches the real login keychain, so it only runs when asked:
    /// `CAIRN_KEYCHAIN_TESTS=1 swift test --filter keychain`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CAIRN_KEYCHAIN_TESTS"] == "1"))
    func keychainRoundTrip() throws {
        let s = KeychainSecretStore(service: "dev.cairn.tests")
        let account = "test-\(UUID().uuidString)"
        try s.setSecret("secret-value", for: account)
        #expect(s.secret(for: account) == "secret-value")
        try s.setSecret("updated", for: account)
        #expect(s.secret(for: account) == "updated")
        try s.setSecret(nil, for: account)
        #expect(s.secret(for: account) == nil)
    }
}
