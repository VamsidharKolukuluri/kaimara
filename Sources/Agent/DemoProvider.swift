import Foundation
import Providers

/// An offline, deterministic provider for demos and tests. It drives the real
/// tool loop: list_files -> read_file -> propose_edit -> final answer. The
/// edit inserts one line after the first line of README.md (or another
/// Markdown/text file), or creates CAIRN_DEMO.md when there is none, so the
/// checkpoint, review and rewind flow can be tried without an API key.
public struct DemoProvider: ChatProvider {
    public let providerID = "demo"
    /// Delay between streamed chunks, to make streaming visible in the UI.
    public var chunkDelay: Duration

    public init(chunkDelay: Duration = .milliseconds(25)) { self.chunkDelay = chunkDelay }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        if request.system?.hasPrefix(InlineEdit.marker) == true { return inlineEdit(request) }
        let plan = Self.nextStep(for: request)
        let delay = chunkDelay
        return AsyncThrowingStream { c in
            let task = Task {
                do {
                    let promptTokens = request.messages.reduce(0) { $0 + Self.roughTokens($1) }
                    c.yield(.usage(Usage(inputTokens: promptTokens)))
                    for word in plan.text.split(separator: " ", omittingEmptySubsequences: false) {
                        try await Task.sleep(for: delay)
                        c.yield(.textDelta(String(word) + " "))
                    }
                    if let call = plan.call {
                        try await Task.sleep(for: delay)
                        c.yield(.toolCall(call))
                    }
                    c.yield(.usage(Usage(outputTokens: max(1, plan.text.count / 4))))
                    c.yield(.stop(plan.call == nil ? .endTurn : .toolUse))
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in task.cancel() }
        }
    }

    /// Streams the inline-edit demo reply in small chunks, newlines included.
    private func inlineEdit(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        let reply = InlineEdit.demoReply(for: request)
        let delay = chunkDelay
        return AsyncThrowingStream { c in
            let task = Task {
                do {
                    var rest = Substring(reply)
                    while !rest.isEmpty {
                        try await Task.sleep(for: delay)
                        c.yield(.textDelta(String(rest.prefix(6))))
                        rest = rest.dropFirst(6)
                    }
                    c.yield(.usage(Usage(outputTokens: max(1, reply.count / 4))))
                    c.yield(.stop(.endTurn))
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in task.cancel() }
        }
    }

    struct Step { let text: String; let call: ToolCall? }

    static func roughTokens(_ m: ChatMessage) -> Int {
        m.content.reduce(0) { n, p in
            switch p {
            case .text(let t): return n + t.count / 4
            case .toolResult(let r): return n + r.content.count / 4
            case .toolUse(let c): return n + c.input.serialized().count / 4
            case .opaque: return n
            }
        }
    }

    static func nextStep(for request: ChatRequest) -> Step {
        let prompt = request.messages.last { $0.role == .user && !$0.text.isEmpty }?.text ?? ""
        // The most recent tool result in this turn decides the next step.
        guard let last = request.messages.last, last.role == .user,
              case .toolResult(let result)? = last.content.last else {
            return Step(text: "I'll look around the workspace first.",
                        call: ToolCall(id: "demo-1", name: "list_files", input: .object([:])))
        }
        switch result.toolName {
        case "list_files":
            let files = result.content.split(separator: "\n").map(String.init)
            let target = files.first { $0.lowercased() == "readme.md" }
                ?? files.first { $0.hasSuffix(".md") || $0.hasSuffix(".txt") }
            if let target {
                return Step(text: "Reading \(target).", call: ToolCall(id: "demo-2", name: "read_file", input: ["path": .string(target)]))
            }
            return Step(text: "There is no README, so I'll create a note.",
                        call: ToolCall(id: "demo-3", name: "propose_edit", input: [
                            "path": "CAIRN_DEMO.md", "old_string": "", "new_string": .string("# Cairn demo\n\n\(noteLine(prompt))\n"),
                        ]))
        case "read_file":
            let path = request.messages.flatMap(\.toolCalls).last { $0.name == "read_file" }?.input["path"]?.stringValue ?? "README.md"
            // Lines look like "     1\tcontent"; take the first one's content.
            let firstLine = result.content.split(separator: "\n", omittingEmptySubsequences: false).first
                .map { line -> String in
                    guard let tab = line.firstIndex(of: "\t") else { return String(line) }
                    return String(line[line.index(after: tab)...])
                } ?? ""
            if result.isError || firstLine.isEmpty || result.content == "(empty file)" {
                return Step(text: "That file is empty, so I'll create a note instead.",
                            call: ToolCall(id: "demo-3", name: "propose_edit", input: [
                                "path": "CAIRN_DEMO.md", "old_string": "", "new_string": .string("# Cairn demo\n\n\(noteLine(prompt))\n"),
                            ]))
            }
            return Step(text: "Adding a note under the first line of \(path).",
                        call: ToolCall(id: "demo-3", name: "propose_edit", input: [
                            "path": .string(path), "old_string": .string(firstLine),
                            "new_string": .string(firstLine + "\n\n" + noteLine(prompt)),
                        ]))
        case "propose_edit":
            if result.isError {
                return Step(text: "The edit failed: \(result.content)", call: nil)
            }
            return Step(text: "Done. \(result.content) Review the hunk below: Accept keeps it, Reject reverts it, and the checkpoint lets you rewind the whole turn.", call: nil)
        default:
            return Step(text: "Done.", call: nil)
        }
    }

    static func noteLine(_ prompt: String) -> String {
        let p = prompt.replacingOccurrences(of: "\n", with: " ").prefix(120)
        return "> Cairn demo edit: \(p)"
    }
}
