import Foundation
import Testing
@testable import Providers

enum Fixture {
    static func text(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }
    static func lines(_ name: String) throws -> [String] {
        try text(name).components(separatedBy: "\n")
    }
}

/// Replays fixture lines and records the request that would have been sent.
final class FixtureTransport: LineTransport, @unchecked Sendable {
    let lines: [String]
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    init(lines: [String]) { self.lines = lines }

    func lines(for request: URLRequest) -> AsyncThrowingStream<String, Error> {
        lock.lock(); _requests.append(request); lock.unlock()
        let lines = self.lines
        return AsyncThrowingStream { c in
            for l in lines { c.yield(l) }
            c.finish()
        }
    }
}

func collect(_ stream: AsyncThrowingStream<StreamEvent, Error>) async throws -> [StreamEvent] {
    var out: [StreamEvent] = []
    for try await e in stream { out.append(e) }
    return out
}

func parseAll<P: StreamParser>(_ parser: P, _ lines: [String]) throws -> [StreamEvent] {
    var p = parser
    var out: [StreamEvent] = []
    for l in lines { out += try p.consume(line: l) }
    out += try p.finish()
    return out
}

extension Array where Element == StreamEvent {
    var text: String { compactMap { if case .textDelta(let t) = $0 { return t }; return nil }.joined() }
    var toolCalls: [ToolCall] { compactMap { if case .toolCall(let c) = $0 { return c }; return nil } }
    var totalUsage: Usage { reduce(Usage()) { if case .usage(let u) = $1 { return $0 + u }; return $0 } }
    var stop: StopReason? { compactMap { if case .stop(let s) = $0 { return s }; return nil }.last }
}

func bodyJSON(_ r: URLRequest) throws -> JSONValue {
    try JSONValue.parse(try #require(r.httpBody))
}

/// A conversation exercising every content kind.
let sampleRequest = ChatRequest(
    model: "test-model",
    system: "You are terse.",
    messages: [
        .user("Fix the bug"),
        ChatMessage(role: .assistant, content: [
            .opaque(provider: "anthropic", block: ["type": "thinking", "thinking": "", "signature": "sig"]),
            .text("Reading."),
            .toolUse(ToolCall(id: "t1", name: "read_file", input: ["path": "a.txt"])),
        ]),
        ChatMessage(role: .user, content: [
            .toolResult(ToolResult(toolCallId: "t1", toolName: "read_file", content: "hello", isError: false)),
        ]),
    ],
    tools: [ToolSpec(name: "read_file", description: "Read a file",
                     inputSchema: ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]])],
    maxTokens: 1024
)
