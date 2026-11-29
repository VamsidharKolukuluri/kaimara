import Foundation
import Testing
@testable import Agent
@testable import Providers

@Suite("ToolDisplay")
struct ToolDisplayTests {
    func call(_ name: String, _ input: [String: JSONValue]) -> ToolCall { ToolCall(id: "1", name: name, input: .object(input)) }

    @Test func titlesLikeTheTerminal() {
        let root = URL(fileURLWithPath: "/tmp/proj")
        #expect(ToolDisplay.make(call("Bash", ["command": .string("swift test\n--x")])) == .init(title: "Bash", argument: "swift test …"))
        #expect(ToolDisplay.make(call("Read", ["file_path": .string("/tmp/proj/src/a.swift")]), root: root).argument == "src/a.swift")
        #expect(ToolDisplay.make(call("Edit", ["file_path": .string("/tmp/proj/a.txt")]), root: root).title == "Update")
        #expect(ToolDisplay.make(call("Grep", ["pattern": .string("TODO")])).argument == "pattern: \"TODO\"")
        #expect(ToolDisplay.make(call("run_command", ["command": .string("ls")])).title == "Bash")
        #expect(ToolDisplay.make(call("propose_edit", ["path": .string("n.md"), "old_string": .string("")])).title == "Write")
    }

    @Test func results() {
        let bash = call("Bash", ["command": .string("seq 6")])
        let r = ToolDisplay.result(bash, ToolOutput("1\n2\n3\n4\n5\n6\n"))
        #expect(r.summary == nil && r.lines == ["1", "2", "3", "4"] && r.more == 2)
        let ours = ToolDisplay.result(call("run_command", [:]), ToolOutput("exit status: 0\noutput:\nhi"))
        #expect(ours.lines == ["hi"])
        let edit = call("Edit", ["file_path": .string("a.txt"), "old_string": .string("a\nb\nc"), "new_string": .string("a\nB\nc\nd")])
        #expect(ToolDisplay.result(edit, ToolOutput("ok")).summary == "Updated a.txt with 2 additions and 1 removal")
        #expect(ToolDisplay.result(call("Read", [:]), ToolOutput("x\ny")).summary == "Read 2 lines")
        #expect(ToolDisplay.result(bash, ToolOutput("boom\nat line 3", isError: true)).summary == "Error: boom")
    }

    @Test func diffKeepsContextNearChanges() {
        let d = ToolDisplay.lineDiff("1\n2\n3\n4\n5\n6\n7\n8", "1\n2\n3\n4\nfive\n6\n7\n8", context: 1)
        #expect(d.map(\.text) == ["4", "5", "five", "6"])
        #expect(d.map(\.kind) == [.context, .removed, .added, .context])
    }

    @Test func todos() {
        let t = call("TodoWrite", ["todos": .array([
            .object(["content": .string("Write tests"), "status": .string("completed"), "activeForm": .string("Writing tests")]),
            .object(["content": .string("Fix bug"), "status": .string("in_progress"), "activeForm": .string("Fixing bug")]),
            .object(["content": .string("Ship"), "status": .string("pending")]),
        ])])
        #expect(ToolDisplay.todos(t) == [.init(text: "Write tests", state: .completed), .init(text: "Fixing bug", state: .inProgress), .init(text: "Ship", state: .pending)])
    }
}

@Suite("ClaudeCodeSession")
struct ClaudeCodeSessionTests {
    @Test func permissionRequestRoundTrip() throws {
        let line = #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Write","input":{"file_path":"/x/note.txt","content":"hello"},"description":"note.txt","permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}],"tool_use_id":"t1"}}"#
        let req = try #require(ClaudeCodeProvider.permissionRequest(in: line))
        #expect(req.id == "r1" && req.toolName == "Write" && req.toolUseID == "t1" && req.suggestions.count == 1)
        let allow = try JSONValue.parse(ClaudeCodeProvider.permissionResponseLine(requestID: "r1", input: req.input, decision: .allow(remember: req.suggestions)))
        #expect(allow["response"]?["request_id"]?.stringValue == "r1")
        #expect(allow["response"]?["response"]?["behavior"]?.stringValue == "allow")
        #expect(allow["response"]?["response"]?["updatedInput"]?["content"]?.stringValue == "hello")
        #expect(allow["response"]?["response"]?["updatedPermissions"]?.arrayValue?.count == 1)
        let deny = try JSONValue.parse(ClaudeCodeProvider.permissionResponseLine(requestID: "r1", input: req.input, decision: .deny(message: "use notes/")))
        #expect(deny["response"]?["response"]?["message"]?.stringValue == "use notes/")
        #expect(ClaudeCodeProvider.permissionRequest(in: #"{"type":"assistant"}"#) == nil)
    }

    @Test func sessionArguments() throws {
        let p = ClaudeCodeProvider(executable: URL(fileURLWithPath: "/usr/bin/false"), workspace: URL(fileURLWithPath: "/tmp"))
        var args = p.arguments(model: "default", system: nil)
        #expect(args.contains("--input-format") && args.contains("stdio") && args.contains("default") && !args.contains("--resume"))
        p.sessionID = "abc"
        p.permissionMode = "plan"
        args = p.arguments(model: "sonnet", system: "x")
        #expect(args.contains("--resume") && args.contains("abc") && args.contains("sonnet") && args.contains("plan"))
        #expect(try JSONValue.parse(ClaudeCodeProvider.userMessageLine("hi \"there\""))["message"]?["content"]?.stringValue == "hi \"there\"")
    }

    @Test func parsesActivity() throws {
        var p = ClaudeCodeStreamParser()
        let lines = [
            #"{"type":"system","subtype":"init","session_id":"s1","slash_commands":["compact","init"],"model":"claude-haiku-5-5"}"#,
            #"{"type":"system","subtype":"thinking_tokens","estimated_tokens":331}"#,
            #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1795956600,"rateLimitType":"five_hour","unifiedWindows":{"five_hour":{"utilization":0.45}}}}"#,
            #"{"type":"assistant","parent_tool_use_id":"task1","message":{"content":[{"type":"tool_use","id":"sub1","name":"Read","input":{}},{"type":"text","text":"subagent says"}]}}"#,
        ]
        let events = try lines.flatMap { try p.consume(line: $0) }
        #expect(events.contains(.session(id: "s1")))
        #expect(events.contains(.activity(.commands(["compact", "init"]))))
        #expect(events.contains(.activity(.thinking(estimatedTokens: 331))))
        #expect(events.contains { if case .activity(.rateLimit(let r)) = $0 { return r.utilization == 0.45 && r.window == "five_hour" }; return false })
        #expect(events.contains(.activity(.toolParent(toolUseID: "sub1", parentID: "task1"))))
        #expect(!events.contains(.textDelta("subagent says")), "a subagent's text stays out of the reply")
    }
}

@Suite("ToolDisplayPaths")
struct ToolDisplayPathTests {
    @Test func resultSummaryUsesProjectPaths() {
        let c = ToolCall(id: "1", name: "Edit", input: .object(["file_path": .string("/tmp/p/src/a.swift"), "old_string": .string("a"), "new_string": .string("b")]))
        #expect(ToolDisplay.result(c, ToolOutput("ok"), root: URL(fileURLWithPath: "/tmp/p")).summary == "Updated src/a.swift with 1 addition and 1 removal")
    }
}
