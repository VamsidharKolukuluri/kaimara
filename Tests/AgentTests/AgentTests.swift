import Foundation
import Testing
@testable import Agent
@testable import GitKit
@testable import Providers

/// A temp git repo for agent tests.
final class Sandbox {
    let url: URL
    let git: Git
    init(files: [String: String] = ["README.md": "# Project\n\nIntro.\n", "src/main.py": "def add(a, b):\n    return a - b\n"]) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-agent-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        git = Git(root: url)
        try git.run(["init", "-q", "-b", "main"])
        try git.run(["config", "user.name", "T"]); try git.run(["config", "user.email", "t@e.x"])
        for (p, t) in files { try write(p, t) }
        try git.run(["add", "-A"]); try git.run(["commit", "-q", "-m", "init"])
    }
    deinit { try? FileManager.default.removeItem(at: url) }
    func write(_ p: String, _ t: String) throws {
        let f = url.appendingPathComponent(p)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(t.utf8).write(to: f)
    }
    func read(_ p: String) -> String? {
        (try? Data(contentsOf: url.appendingPathComponent(p))).map { String(decoding: $0, as: UTF8.self) }
    }
    var workspace: Workspace { Workspace(root: url) }
}

/// Replays a fixed list of model responses, one per request, and records requests.
final class ScriptedProvider: ChatProvider, @unchecked Sendable {
    let providerID: String
    let executesToolsItself: Bool
    private let lock = NSLock()
    private var responses: [[StreamEvent]]
    private(set) var requests: [ChatRequest] = []
    /// Runs when a stream starts, i.e. after the turn's checkpoint was taken
    /// (simulates an external agent editing files during the turn).
    var onStream: (@Sendable () -> Void)?
    init(id: String = "scripted", external: Bool = false, _ responses: [[StreamEvent]]) {
        providerID = id; executesToolsItself = external; self.responses = responses
    }
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.lock()
        requests.append(request)
        let next = responses.isEmpty ? [.textDelta("(no more script)"), .stop(.endTurn)] : responses.removeFirst()
        lock.unlock()
        onStream?()
        return AsyncThrowingStream { c in
            for e in next { c.yield(e) }
            c.finish()
        }
    }
}

struct Failing: ChatProvider {
    let providerID = "failing"
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { c in
            c.yield(.textDelta("partial"))
            c.finish(throwing: ProviderError.http(status: 529, body: "overloaded"))
        }
    }
}

func run(_ session: AgentSession, _ prompt: String) async -> [AgentEvent] {
    var out: [AgentEvent] = []
    for await e in session.send(prompt) { out.append(e) }
    return out
}

extension Array where Element == AgentEvent {
    var text: String { compactMap { if case .textDelta(let t) = $0 { return t }; return nil }.joined() }
    var review: TurnReview? { compactMap { if case .review(let r) = $0 { return r }; return nil }.last }
    var errors: [String] { compactMap { if case .error(let e) = $0 { return e }; return nil } }
    var results: [ToolOutput] { compactMap { if case .toolResult(_, let o) = $0 { return o }; return nil } }
    var checkpoint: Checkpoint? { compactMap { if case .turnStarted(_, let c) = $0 { return c }; return nil }.first }
}

func call(_ id: String, _ name: String, _ input: JSONValue) -> StreamEvent { .toolCall(ToolCall(id: id, name: name, input: input)) }

@Suite struct WorkspaceTests {
    @Test func confinesPaths() throws {
        let s = try Sandbox()
        let w = s.workspace
        #expect(try w.resolve("src/main.py").path.hasSuffix("src/main.py"))
        #expect(throws: WorkspaceError.self) { try w.resolve("../outside.txt") }
        #expect(throws: WorkspaceError.self) { try w.resolve("/etc/passwd") }
        #expect(throws: WorkspaceError.self) { try w.resolve("src/../../x") }
        #expect(throws: WorkspaceError.self) { try w.resolve(".git/config") }
        // A symlink pointing outside the workspace is rejected too.
        try FileManager.default.createSymbolicLink(atPath: s.url.appendingPathComponent("escape").path, withDestinationPath: "/tmp")
        #expect(throws: WorkspaceError.self) { try w.resolve("escape/file.txt") }
        #expect(try w.resolve(s.url.appendingPathComponent("README.md").path).lastPathComponent == "README.md")
    }

    @Test func listReadSearch() throws {
        let s = try Sandbox()
        try s.write(".gitignore", "*.log\n")
        try s.write("x.log", "ignored")
        let w = s.workspace
        let files = try w.listFiles()
        #expect(files.contains("README.md") && files.contains("src/main.py") && !files.contains("x.log"))
        #expect(try w.listFiles(under: "src") == ["src/main.py"])
        #expect(try w.readNumbered("src/main.py") == "     1\tdef add(a, b):\n     2\t    return a - b")
        #expect(try w.readNumbered("src/main.py", startLine: 2, endLine: 2) == "     2\t    return a - b")
        let hits = try w.search("RETURN")
        #expect(hits == [Workspace.SearchHit(path: "src/main.py", line: 2, text: "    return a - b")])
        #expect(try w.search("a [-+] b", regex: true).count == 1)
    }

    @Test func listingWithoutGit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-nogit-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("node_modules/x"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("a".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: dir.appendingPathComponent("node_modules/x/b.js"))
        let w = Workspace(root: dir)
        #expect(w.git == nil)
        #expect(try w.listFiles() == ["a.txt"])
    }

    @Test func editRules() throws {
        let s = try Sandbox(files: ["a.txt": "x\nx\ny\n"])
        let w = s.workspace
        #expect(throws: WorkspaceError.self) { try w.applyEdit(path: "a.txt", old: "x", new: "z") } // ambiguous
        #expect(throws: WorkspaceError.self) { try w.applyEdit(path: "a.txt", old: "nope", new: "z") }
        #expect(throws: WorkspaceError.self) { try w.applyEdit(path: "a.txt", old: "", new: "z") } // exists
        #expect(try w.applyEdit(path: "a.txt", old: "y", new: "Y") == .modified)
        #expect(s.read("a.txt") == "x\nx\nY\n")
        #expect(try w.applyEdit(path: "new/dir/b.txt", old: "", new: "hi\n") == .created)
        #expect(s.read("new/dir/b.txt") == "hi\n")
        #expect(throws: WorkspaceError.self) { try w.applyEdit(path: "../evil.txt", old: "", new: "x") }
    }
}

@Suite struct AgentLoopTests {
    @Test func toolLoopWithCheckpointReviewAndRewind() async throws {
        let s = try Sandbox()
        let provider = ScriptedProvider([
            [.textDelta("Let me read it."), call("c1", "read_file", ["path": "src/main.py"]), .usage(Usage(inputTokens: 1000, outputTokens: 50)), .stop(.toolUse)],
            [call("c2", "propose_edit", ["path": "src/main.py", "old_string": "return a - b", "new_string": "return a + b"]), .stop(.toolUse)],
            [.textDelta("Fixed."), .usage(Usage(inputTokens: 1200, outputTokens: 10)), .stop(.endTurn)],
        ])
        let session = AgentSession(workspace: s.workspace, provider: provider, model: "claude-sonnet-5-5", approval: AutoApproval(allow: false))
        let events = await run(session, "fix add")

        #expect(events.errors.isEmpty)
        #expect(events.text == "Let me read it.Fixed.")
        #expect(s.read("src/main.py") == "def add(a, b):\n    return a + b\n")
        // The second request carried the tool result back to the model.
        #expect(provider.requests.count == 3)
        let toolResultMsg = provider.requests[1].messages.last!
        guard case .toolResult(let r) = toolResultMsg.content.first else { Issue.record("no tool result"); return }
        #expect(r.toolCallId == "c1" && r.content.contains("return a - b"))
        #expect(provider.requests[0].tools.map(\.name) == ["list_files", "read_file", "search_text", "propose_edit", "run_command"])

        // Checkpoint taken before the edit; review shows exactly the agent's hunk.
        let cp = try #require(events.checkpoint)
        #expect(String(decoding: CheckpointStore(git: s.git).contents(of: "src/main.py", in: cp)!, as: UTF8.self).contains("a - b"))
        let review = try #require(events.review)
        #expect(review.files.map(\.path) == ["src/main.py"])
        #expect(review.files[0].hunks.count == 1)

        // Usage and cost are metered (sonnet-5-5: $2 in / $10 out per MTok).
        let meter = await session.meter
        #expect(meter.totalTokens == 2260)
        #expect(abs(meter.totalCostUSD - (2200 * 2 + 60 * 10) / 1_000_000) < 1e-12)

        // Rewind restores the pre-turn state without touching the index or HEAD.
        let head = s.git.headCommit()
        try CheckpointStore(git: s.git).rewind(to: cp)
        #expect(s.read("src/main.py") == "def add(a, b):\n    return a - b\n")
        #expect(s.git.headCommit() == head)
        #expect(try s.git.status().entries.isEmpty)
    }

    @Test func perHunkAcceptAndReject() async throws {
        let body = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let s = try Sandbox(files: ["f.txt": body])
        let provider = ScriptedProvider([
            [call("a", "propose_edit", ["path": "f.txt", "old_string": "line 2\n", "new_string": "LINE TWO\n"]),
             call("b", "propose_edit", ["path": "f.txt", "old_string": "line 19\n", "new_string": "LINE NINETEEN\n"]), .stop(.toolUse)],
            [.textDelta("ok"), .stop(.endTurn)],
        ])
        let session = AgentSession(workspace: s.workspace, provider: provider, model: "m", approval: AutoApproval(allow: false))
        let events = await run(session, "shout")
        let review = try #require(events.review)
        #expect(review.files[0].hunks.count == 2)

        let rc = ReviewController(store: CheckpointStore(git: s.git))
        let first = review.files[0].hunks[0]
        let accepted: Set<String> = [ReviewController.key("f.txt", first)]
        var pending = try rc.pending(review, accepted: accepted)
        #expect(pending[0].hunks.count == 1 && pending[0].hunks[0].lines.contains { $0.text == "LINE NINETEEN" })

        try rc.reject(pending[0].hunks[0], in: pending[0])
        #expect(s.read("f.txt")?.contains("LINE TWO") == true)
        #expect(s.read("f.txt")?.contains("line 19") == true)
        pending = try rc.pending(review, accepted: accepted)
        #expect(pending.isEmpty, "the accepted hunk keeps its identity after the other is rejected")
    }

    @Test func rejectWholeFileRestoresCreatedAndModified() async throws {
        let s = try Sandbox()
        let provider = ScriptedProvider([
            [call("a", "propose_edit", ["path": "new.txt", "old_string": "", "new_string": "fresh\n"]),
             call("b", "propose_edit", ["path": "README.md", "old_string": "Intro.", "new_string": "Changed."]), .stop(.toolUse)],
            [.stop(.endTurn)],
        ])
        let session = AgentSession(workspace: s.workspace, provider: provider, model: "m", approval: AutoApproval(allow: false))
        let review = try #require(await run(session, "go").review)
        let rc = ReviewController(store: CheckpointStore(git: s.git))
        try rc.rejectFile("new.txt", review: review)
        try rc.rejectFile("README.md", review: review)
        #expect(s.read("new.txt") == nil)
        #expect(s.read("README.md") == "# Project\n\nIntro.\n")
    }

    @Test func runCommandApproval() async throws {
        let s = try Sandbox()
        let script: () -> ScriptedProvider = {
            ScriptedProvider([
                [call("r", "run_command", ["command": "echo hello > out.txt; echo done"]), .stop(.toolUse)],
                [.stop(.endTurn)],
            ])
        }
        let denied = await run(AgentSession(workspace: s.workspace, provider: script(), model: "m", approval: AutoApproval(allow: false)), "run")
        #expect(denied.results.first?.isError == true)
        #expect(denied.results.first?.content.contains("denied") == true)
        #expect(s.read("out.txt") == nil)

        let allowed = await run(AgentSession(workspace: s.workspace, provider: script(), model: "m", approval: AutoApproval(allow: true)), "run")
        #expect(allowed.results.first?.isError == false)
        #expect(allowed.results.first?.content.contains("done") == true)
        #expect(s.read("out.txt") == "hello\n")
        // Command side effects are part of the reviewed changes too.
        #expect(allowed.review?.files.map(\.path) == ["out.txt"])
    }

    @Test func unknownToolAndBadEditAreReportedToTheModel() async throws {
        let s = try Sandbox()
        let provider = ScriptedProvider([
            [call("x", "delete_everything", [:]), call("y", "propose_edit", ["path": "README.md", "old_string": "missing", "new_string": "z"]), .stop(.toolUse)],
            [.textDelta("sorry"), .stop(.endTurn)],
        ])
        let events = await run(AgentSession(workspace: s.workspace, provider: provider, model: "m", approval: AutoApproval(allow: false)), "x")
        #expect(events.results.count == 2 && events.results.allSatisfy(\.isError))
        #expect(events.review == nil, "no changes, no review")
        #expect(provider.requests.count == 2)
    }

    @Test func providerErrorStillProducesReview() async throws {
        let s = try Sandbox()
        try s.write("README.md", "dirty before turn\n")
        let session = AgentSession(workspace: s.workspace, provider: Failing(), model: "m", approval: AutoApproval(allow: false))
        let events = await run(session, "x")
        #expect(events.errors.first?.contains("529") == true)
        #expect(events.review == nil, "the user's own pre-turn edits are in the checkpoint, not the review")
        // The partial text is kept so the conversation stays well-formed.
        #expect(await session.messages.last?.text == "partial")
    }

    @Test func stepLimit() async throws {
        let s = try Sandbox()
        let loops = (0..<5).map { i in [call("l\(i)", "list_files", [:]), StreamEvent.stop(.toolUse)] }
        let session = AgentSession(workspace: s.workspace, provider: ScriptedProvider(loops), model: "m", approval: AutoApproval(allow: false))
        await session.setMaxSteps(3)
        let events = await run(session, "loop")
        #expect(events.errors.last?.contains("3 steps") == true)
    }

    @Test func externalAgentToolsAreDisplayedNotExecuted() async throws {
        let s = try Sandbox()
        // Simulates Claude Code: it reports tool calls/results and edits files itself.
        let provider = ScriptedProvider(id: "claude-code", external: true, [[
            .session(id: "sess"),
            call("t1", "Edit", ["file_path": "README.md"]),
            .externalToolResult(ToolResult(toolCallId: "t1", toolName: "Edit", content: "updated")),
            .textDelta("Edited."),
            .usage(Usage(inputTokens: 10, outputTokens: 5, reportedCostUSD: 0.02)),
            .stop(.endTurn),
        ]])
        let readme = s.url.appendingPathComponent("README.md")
        provider.onStream = { try? Data("# Project\n\nEdited externally.\n".utf8).write(to: readme) }
        let session = AgentSession(workspace: s.workspace, provider: provider, model: "default", approval: AutoApproval(allow: false))
        var events: [AgentEvent] = []
        for await e in session.send("edit readme") { events.append(e) }
        #expect(provider.requests.count == 1, "no local tool loop")
        #expect(provider.requests[0].tools.isEmpty)
        #expect(events.results.first?.content == "updated")
        #expect(events.review?.files.map(\.path) == ["README.md"])
        #expect(await session.meter.totalCostUSD == 0.02)
    }

    @Test func noGitMeansNoCheckpointButAgentRuns() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-nogit-\(UUID())").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = AgentSession(workspace: Workspace(root: dir), provider: ScriptedProvider([[.textDelta("hi"), .stop(.endTurn)]]), model: "m", approval: AutoApproval(allow: false))
        let events = await run(session, "hi")
        #expect(events.checkpoint == nil && events.text == "hi")
    }

    @Test func switchingProviderDropsOpaqueBlocks() async throws {
        let s = try Sandbox()
        let first = ScriptedProvider(id: "anthropic", [[.opaque(provider: "anthropic", block: ["type": "thinking"]), .textDelta("a"), .stop(.endTurn)]])
        let session = AgentSession(workspace: s.workspace, provider: first, model: "m", approval: AutoApproval(allow: false))
        _ = await run(session, "one")
        let second = ScriptedProvider(id: "openai", [[.textDelta("b"), .stop(.endTurn)]])
        await session.setProvider(second, model: "gpt")
        _ = await run(session, "two")
        let sent = second.requests[0].messages
        #expect(!sent.contains { $0.content.contains { if case .opaque = $0 { return true }; return false } })
        #expect(sent.map(\.text) == ["one", "a", "two"])
    }
}

@Suite struct DemoProviderTests {
    @Test func fullOfflineRoundTrip() async throws {
        let s = try Sandbox()
        let session = AgentSession(workspace: s.workspace, provider: DemoProvider(chunkDelay: .zero), model: "demo", approval: AutoApproval(allow: false))
        let events = await run(session, "say hello")
        #expect(events.errors.isEmpty)
        #expect(s.read("README.md") == "# Project\n\n> Kaimara demo edit: say hello\n\nIntro.\n")
        let review = try #require(events.review)
        #expect(review.files.map(\.path) == ["README.md"])
        #expect(await session.meter.totalCostUSD == 0)
        // Rewind brings the README back.
        try CheckpointStore(git: s.git).rewind(to: review.checkpoint)
        #expect(s.read("README.md") == "# Project\n\nIntro.\n")
    }

    @Test func createsFileWhenNoReadme() async throws {
        let s = try Sandbox(files: ["main.go": "package main\n"])
        let events = await run(AgentSession(workspace: s.workspace, provider: DemoProvider(chunkDelay: .zero), model: "demo", approval: AutoApproval(allow: false)), "hi")
        #expect(s.read("KAIMARA_DEMO.md")?.contains("hi") == true)
        #expect(events.review?.files.first?.isNewFile == true)
    }
}

@Suite struct ProviderConfigTests {
    @Test func factory() throws {
        let secrets = InMemorySecretStore()
        let ws = URL(fileURLWithPath: "/tmp")
        let anthropic = ProviderConfig.defaults.first { $0.id == "anthropic" }!
        #expect(throws: ProviderError.missingAPIKey("Anthropic API")) { try anthropic.makeProvider(secrets: secrets, workspace: ws) }
        try secrets.setSecret("k", for: anthropic.keychainAccount)
        #expect(try anthropic.makeProvider(secrets: secrets, workspace: ws).providerID == "anthropic")
        let ollama = ProviderConfig.defaults.first { $0.id == "ollama" }!
        #expect(try ollama.makeProvider(secrets: secrets, workspace: ws).providerID == "ollama")
        var bad = ollama; bad.baseURL = "not a url"
        #expect(throws: ProviderError.self) { try bad.makeProvider(secrets: secrets, workspace: ws) }
        #expect(try ProviderConfig.defaults[0].makeProvider(secrets: secrets, workspace: ws).providerID == "demo")
    }

    @Test func configsRoundTripWithoutSecrets() throws {
        let data = try JSONEncoder().encode(ProviderConfig.defaults)
        #expect(try JSONDecoder().decode([ProviderConfig].self, from: data) == ProviderConfig.defaults)
        // Only the `usesAPIKey` flag is stored; no key material or key field.
        let json = String(decoding: data, as: UTF8.self).lowercased()
        #expect(!json.contains("\"apikey\"") && !json.contains("secret") && !json.contains("sk-"))
    }
}

@Suite struct EditorContextSessionTests {
    @Test func contextGoesToTheModelNotTheCheckpointLabel() async throws {
        let s = try Sandbox()
        let provider = ScriptedProvider([[.textDelta("ok"), .stop(.endTurn)]])
        let session = AgentSession(workspace: s.workspace, provider: provider, model: "m", approval: AutoApproval(allow: false))
        let ctx = EditorContext(activeFile: "src/main.py", language: "Python", caretLine: 2,
                                selection: ("    return a - b\n", 2), openFiles: ["src/main.py"])
        var events: [AgentEvent] = []
        for await e in session.send("fix this", context: ctx) { events.append(e) }
        let sent = provider.requests.first?.messages.first?.text ?? ""
        #expect(sent.hasPrefix("<context>\nThe user is looking at src/main.py (Python), caret on line 2."))
        #expect(sent.contains("     2\t    return a - b"))
        #expect(sent.hasSuffix("\n\nfix this"))
        #expect(provider.requests.first?.system?.contains("<context>") == true)
        let label = try CheckpointStore(git: s.git).list().last?.label ?? ""
        #expect(label == "Turn 1: fix this")
    }
}

@Suite struct AgentModeTests {
    @Test func planModeOnlyReadsAndMakesNoCheckpoint() async throws {
        let s = try Sandbox()
        let provider = ScriptedProvider([
            [call("e", "propose_edit", ["path": "README.md", "old_string": "", "new_string": "x"]), .stop(.toolUse)],
            [.textDelta("1. Do it"), .stop(.endTurn)],
        ])
        let session = AgentSession(workspace: s.workspace, provider: provider, model: "m", approval: AutoApproval(allow: true))
        await session.setMode(.plan)
        let events = await run(session, "plan it")
        #expect(provider.requests[0].tools.map(\.name) == ["list_files", "read_file", "search_text"])
        #expect(provider.requests[0].system?.contains("PLAN MODE") == true)
        #expect(events.results.first?.isError == true && events.results.first?.content.contains("Plan mode") == true)
        #expect(events.review == nil)
        #expect(events.checkpoint == nil)
    }
}

@Suite struct DemoPlanTests {
    @Test func demoPlansInPlanMode() async throws {
        let s = try Sandbox()
        let session = AgentSession(workspace: s.workspace, provider: DemoProvider(chunkDelay: .zero), model: "demo", approval: AutoApproval(allow: true))
        await session.setMode(.plan)
        let events = await run(session, "Add a note")
        let text = events.compactMap { if case .textDelta(let t) = $0 { return t }; return nil }.joined()
        #expect(text.contains("## Plan for README.md"))
        #expect(text.contains("```markdown"))
        #expect(events.review == nil)
        #expect(s.read("README.md") == "# Project\n\nIntro.\n")
    }
}

@Suite struct ConversationStoreTests {
    @Test func savesListsLoadsAndPrunes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-conv-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var store = ConversationStore(directory: dir)
        store.limit = 2
        let call = ToolCall(id: "1", name: "read_file", input: ["path": "a.swift"])
        let c1 = Conversation(title: Conversation.title(from: "Fix the bug\nin a.swift"), updated: Date(timeIntervalSince1970: 1),
                              providerID: "demo", model: "demo", turns: 1,
                              messages: [.user("Fix"), .init(role: .assistant, content: [.toolUse(call), .opaque(provider: "x", block: ["k": 1])]),
                                         .init(role: .user, content: [.toolResult(ToolResult(toolCallId: "1", toolName: "read_file", content: "ok"))])],
                              transcript: [.user("Fix"), .tool(call, ToolOutput("ok")), .assistant("Done"), .changes(turn: 1, files: ["a.swift"])])
        try store.save(c1)
        #expect(try store.load(c1.id) == c1)
        #expect(c1.title == "Fix the bug in a.swift")
        let c2 = Conversation(title: "two", updated: Date(timeIntervalSince1970: 2), providerID: "demo", model: "demo", turns: 1, messages: [], transcript: [])
        let c3 = Conversation(title: "three", updated: Date(timeIntervalSince1970: 3), providerID: "demo", model: "demo", turns: 1, messages: [], transcript: [])
        try store.save(c2); try store.save(c3)
        #expect(store.list().map(\.title) == ["three", "two"], "newest first, oldest pruned")
        store.delete(c3.id)
        #expect(store.list().map(\.title) == ["two"])
    }

    @Test func restoredSessionContinuesTheConversation() async throws {
        let s = try Sandbox()
        let provider = ScriptedProvider([[.textDelta("again"), .stop(.endTurn)]])
        let session = AgentSession(workspace: s.workspace, provider: provider, model: "m", approval: AutoApproval(allow: false))
        await session.restore([.user("first"), .assistant("answer")], turn: 3)
        _ = await run(session, "second")
        #expect(provider.requests[0].messages.map(\.text) == ["first", "answer", "second"])
        #expect(await session.turn == 4)
    }
}

@Suite struct UsageFactsTests {
    @Test func contextWindowsGoByModelFamily() {
        #expect(ContextWindow.tokens(for: "claude-sonnet-5-5") == 200_000)
        #expect(ContextWindow.tokens(for: "gpt-4.1-mini") == 1_000_000)
        #expect(ContextWindow.tokens(for: "some-local-model") == nil)
        #expect(ContextWindow.filled(by: Usage(inputTokens: 10, outputTokens: 99, cacheReadTokens: 200, cacheWriteTokens: 3)) == 213)
    }

    @Test func tokensBecomeEverydayThings() {
        let small = Usage(inputTokens: 2_000, outputTokens: 1_000)
        #expect(abs(UsageFacts.waterML(small) - 0.36) < 0.001)
        #expect(UsageFacts.water(0.36) == "less than 1 ml of water (a few drops)")
        #expect(UsageFacts.water(30) == "about 30 ml of water (an espresso)")
        #expect(UsageFacts.water(2400) == "about 2.4 litres of water (2 bottles)")
        #expect(UsageFacts.energy(5) == "about 5 Wh of electricity (an LED bulb for 30 minutes)")
        #expect(UsageFacts.energy(30) == "about 30 Wh of electricity (2 phone charges)")
        #expect(UsageFacts.tokens(950) == "950" && UsageFacts.tokens(12_340) == "12.3k" && UsageFacts.tokens(2_500_000) == "2.50M")
        #expect(UsageFacts.dollars(0.0042) == "$0.0042" && UsageFacts.dollars(1.5) == "$1.50")
    }

    @Test func aNewLineEachPromptAndSponsorsMixWithTips() throws {
        let house = SponsorLine.lines(from: nil)
        #expect(house == SponsorLine.house && house.allSatisfy { $0.kind == .tip && $0.label == "Tip" })
        #expect(SponsorLine.pick(house, turn: 0) != SponsorLine.pick(house, turn: 1))
        #expect(SponsorLine.pick(house, turn: house.count) == SponsorLine.pick(house, turn: 0))
        #expect(SponsorLine.pick([], turn: 3) == nil)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sponsors-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try #"[{"kind":"sponsored","text":"Acme CI: builds in seconds.","link":"https://example.com"},{"kind":"sponsored","text":"  "}]"#
            .write(to: file, atomically: true, encoding: .utf8)
        let mixed = SponsorLine.lines(from: file)
        #expect(mixed.first?.kind == .sponsored && mixed.first?.label == "Sponsored" && mixed.first?.link == "https://example.com")
        #expect(mixed[1].kind == .tip && mixed.filter { $0.kind == .sponsored }.allSatisfy { $0.text.hasPrefix("Acme") })
        // A file that is not a list of lines changes nothing.
        try "nonsense".write(to: file, atomically: true, encoding: .utf8)
        #expect(SponsorLine.lines(from: file) == SponsorLine.house)
    }
}
