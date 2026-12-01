import Foundation
import Providers

/// An offline, deterministic provider for demos and tests. It drives the real
/// tool loop: list_files -> read_file -> propose_edit -> final answer. The
/// edit inserts one line after the first line of README.md (or another
/// Markdown/text file), or creates KAIMARA_DEMO.md when there is none, so the
/// checkpoint, review and rewind flow can be tried without an API key.
public struct DemoProvider: ChatProvider {
    public let providerID = "demo"
    /// Delay between streamed chunks, to make streaming visible in the UI.
    public var chunkDelay: Duration

    public init(chunkDelay: Duration = .milliseconds(25)) { self.chunkDelay = chunkDelay }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        if request.system?.hasPrefix(InlineEdit.marker) == true { return inlineEdit(request) }
        if request.system?.hasPrefix(Completion.marker) == true { return reply(Completion.demoReply(for: request)) }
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
        reply(InlineEdit.demoReply(for: request))
    }

    private func reply(_ reply: String) -> AsyncThrowingStream<StreamEvent, Error> {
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
        let prompt = EditorContext.stripped(request.messages.last { $0.role == .user && !$0.text.isEmpty }?.text ?? "")
        // The most recent tool result in this turn decides the next step.
        guard let last = request.messages.last, last.role == .user,
              case .toolResult(let result)? = last.content.last else {
            // "run <command>" runs it (with the user's approval) in the terminal.
            if prompt.lowercased().hasPrefix("run "), let cmd = Optional(prompt.dropFirst(4).trimmingCharacters(in: .whitespaces)), !cmd.isEmpty {
                return Step(text: "Running it in the terminal.",
                            call: ToolCall(id: "demo-run", name: "run_command", input: ["command": .string(cmd)]))
            }
            return Step(text: "I'll look around the workspace first.",
                        call: ToolCall(id: "demo-1", name: "list_files", input: .object([:])))
        }
        switch result.toolName {
        case "list_files":
            let files = result.content.split(separator: "\n").map(String.init)
            // A file named in the prompt wins (lets the demo edit code, not just the README).
            let named = files.filter { prompt.contains($0) }.max { $0.count < $1.count }
            let target = named ?? files.first { $0.lowercased() == "readme.md" }
                ?? files.first { $0.hasSuffix(".md") || $0.hasSuffix(".txt") }
            if let target {
                return Step(text: "Reading \(target).", call: ToolCall(id: "demo-2", name: "read_file", input: ["path": .string(target)]))
            }
            return Step(text: "There is no README, so I'll create a note.",
                        call: ToolCall(id: "demo-3", name: "propose_edit", input: [
                            "path": "KAIMARA_DEMO.md", "old_string": "", "new_string": .string("# Kaimara demo\n\n\(noteLine(prompt))\n"),
                        ]))
        case "read_file":
            let path = request.messages.flatMap(\.toolCalls).last { $0.name == "read_file" }?.input["path"]?.stringValue ?? "README.md"
            // Lines look like "     1\tcontent"; take the first one's content.
            let firstLine = result.content.split(separator: "\n", omittingEmptySubsequences: false).first
                .map { line -> String in
                    guard let tab = line.firstIndex(of: "\t") else { return String(line) }
                    return String(line[line.index(after: tab)...])
                } ?? ""
            // Plan / Ask mode (no editing tools offered): answer with a plan instead of an edit.
            if !request.tools.contains(where: { $0.name == "propose_edit" }) {
                return Step(text: """
                ## Plan for \(path)
                1. Keep the first line, `\(firstLine.prefix(40))`, as it is.
                2. Add a short note under it that says what the file is for.
                3. Check the preview, then commit.

                The note would read:
                ```markdown
                \(noteLine(prompt))
                ```
                Switch to **Agent** mode (or press *Implement this plan*) to make the change.
                """, call: nil)
            }
            if result.isError || firstLine.isEmpty || result.content == "(empty file)" {
                return Step(text: "That file is empty, so I'll create a note instead.",
                            call: ToolCall(id: "demo-3", name: "propose_edit", input: [
                                "path": "KAIMARA_DEMO.md", "old_string": "", "new_string": .string("# Kaimara demo\n\n\(noteLine(prompt))\n"),
                            ]))
            }
            if !path.hasSuffix(".md") && !path.hasSuffix(".txt"),
               let (old, new) = codeEdit(result.content, prompt: prompt) {
                return Step(text: "Tidying a line in \(path).",
                            call: ToolCall(id: "demo-3", name: "propose_edit", input: [
                                "path": .string(path), "old_string": .string(old), "new_string": .string(new),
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
            return Step(text: "Done. \(result.content) Keep or revert the change here or in the editor; the checkpoint lets you rewind the whole turn.", call: nil)
        case "run_command":
            let status = result.content.split(separator: "\n").first.map(String.init) ?? ""
            if result.content.contains("denied") { return Step(text: "Okay, I didn't run it.", call: nil) }
            return Step(text: "Done (\(status)). The output is in the terminal panel.", call: nil)
        default:
            return Step(text: "Done.", call: nil)
        }
    }

    /// For a code file: replaces the first assignment-like line with a
    /// commented copy and drops the blank line after it, so the review shows
    /// a removed line, an added line and a deletion.
    static func codeEdit(_ numbered: String, prompt: String) -> (String, String)? {
        let lines = numbered.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let tab = line.firstIndex(of: "\t") else { return String(line) }
            return String(line[line.index(after: tab)...])
        }
        guard let i = lines.firstIndex(where: { $0.contains(" = ") || $0.contains(" += ") }) else { return nil }
        let line = lines[i]
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        let comment = line.trimmingCharacters(in: .whitespaces).hasPrefix("#") ? "#" : "//"
        let note = prompt.replacingOccurrences(of: "\n", with: " ").prefix(60)
        var old = line, new = "\(indent)\(comment) Kaimara demo: \(note)\n" + line.replacingOccurrences(of: " = ", with: " = /* tidied */ ")
        if i + 2 < lines.count, lines[i + 1].trimmingCharacters(in: .whitespaces).isEmpty {
            old += "\n" + lines[i + 1] + "\n" + lines[i + 2]
            new += "\n" + lines[i + 2]
        }
        return (old, new)
    }

    static func noteLine(_ prompt: String) -> String {
        let p = prompt.replacingOccurrences(of: "\n", with: " ").prefix(120)
        return "> Kaimara demo edit: \(p)"
    }
}
