import Foundation
import Testing
@testable import Agent
@testable import Providers
@testable import GitKit

@Suite struct InlineEditTests {
    let text = "a\nbb\nccc\ndddd\n" as NSString

    @Test func targetExpandsToWholeLines() {
        // Inside "bb" to inside "ccc" -> "bb\nccc\n".
        #expect(InlineEdit.targetRange(in: text, selection: NSRange(location: 3, length: 4)) == NSRange(location: 2, length: 7))
        // Empty selection -> the caret's line.
        #expect(InlineEdit.targetRange(in: text, selection: NSRange(location: 6, length: 0)) == NSRange(location: 5, length: 4))
        // Ending just after a newline does not take the next line.
        #expect(InlineEdit.targetRange(in: text, selection: NSRange(location: 2, length: 3)) == NSRange(location: 2, length: 3))
        // Last line without a newline.
        let t = "x\ny" as NSString
        #expect(InlineEdit.targetRange(in: t, selection: NSRange(location: 3, length: 0)) == NSRange(location: 2, length: 1))
        // Caret at the very end of a file that ends with a newline: an empty target.
        #expect(InlineEdit.targetRange(in: text, selection: NSRange(location: text.length, length: 0)) == NSRange(location: text.length, length: 0))
    }

    @Test func contextCutsAtLineBoundaries() {
        let big = (1...100).map { "line \($0)" }.joined(separator: "\n") + "\n" as NSString
        let target = InlineEdit.targetRange(in: big, selection: NSRange(location: big.range(of: "line 50").location, length: 0))
        let c = InlineEdit.context(text: big, target: target, path: "f.txt", language: "Plain Text", maxBefore: 40, maxAfter: 30)
        #expect(c.target == "line 50\n")
        #expect(c.before.hasSuffix("line 49\n"))
        #expect(c.before.hasPrefix("line "))          // starts on a full line
        #expect(c.after.hasPrefix("line 51\n"))
        #expect(c.after.hasSuffix("\n"))
        #expect(c.before.count <= 40 && c.after.count <= 30)
    }

    @Test func requestCarriesRevisions() {
        let c = InlineEdit.Context(path: "a.py", language: "Python", before: "x = 1\n", target: "y = 2\n", after: "")
        let r1 = InlineEdit.request(model: "m", context: c, rounds: [], instruction: "rename")
        #expect(r1.system?.hasPrefix(InlineEdit.marker) == true)
        #expect(r1.messages.count == 1)
        #expect(r1.messages[0].text.contains("<selection>\ny = 2\n</selection>"))
        #expect(r1.messages[0].text.hasSuffix("Instruction: rename"))
        let r2 = InlineEdit.request(model: "m", context: c, rounds: [.init(instruction: "rename", result: "z = 2\n")], instruction: "shorter")
        #expect(r2.messages.map(\.role) == [.user, .assistant, .user])
        #expect(r2.messages[1].text == "z = 2\n")
        #expect(r2.messages[2].text.contains("shorter"))
    }

    @Test func cleanStripsFencesAndMatchesNewline() {
        #expect(InlineEdit.clean("```swift\nlet a = 1\n```", original: "let b = 1\n") == "let a = 1\n")
        #expect(InlineEdit.clean("\n```\nx\n```\n\n", original: "y\n") == "x\n")
        #expect(InlineEdit.clean("x", original: "y\n") == "x\n")
        #expect(InlineEdit.clean("x\n", original: "y") == "x")
        #expect(InlineEdit.clean("x\n\n\n", original: "y\n") == "x\n")
        #expect(InlineEdit.clean("<selection>\nx\n</selection>", original: "y\n") == "x\n")
        // A fence in the middle is code, not a wrapper.
        #expect(InlineEdit.clean("a\n```\nb\n", original: "y\n") == "a\n```\nb\n")
        // Deleting everything stays empty.
        #expect(InlineEdit.clean("", original: "y\n") == "")
        // Partial replies: a fence still arriving is hidden.
        #expect(InlineEdit.clean("```sw", original: "y\n", final: false) == "")
        #expect(InlineEdit.clean("```swift\nlet a\n``", original: "y\n", final: false) == "let a\n")
    }

    @Test func diffKeepsCommonLinesAndOrdersRemovalsFirst() {
        let segs = InlineEdit.diff(old: "a\nb\nc\n", new: "a\nB\nc\nd\n")
        #expect(segs == [
            .init(.same, ["a"]), .init(.removed, ["b"]), .init(.added, ["B"]), .init(.same, ["c"]), .init(.added, ["d"]),
        ])
        #expect(InlineEdit.stats(segs).added == 2 && InlineEdit.stats(segs).removed == 1)
        #expect(InlineEdit.diff(old: "", new: "x\n") == [.init(.added, ["x"])])
        #expect(InlineEdit.diff(old: "x\n", new: "") == [.init(.removed, ["x"])])
        #expect(InlineEdit.diff(old: "same\n", new: "same\n") == [.init(.same, ["same"])])
    }

    @Test func displayRangesCoverTheText() {
        let segs = InlineEdit.diff(old: "a\nb", new: "a\nc")
        let d = InlineEdit.display(segs, trailingNewline: false)
        #expect(d.text == "a\nb\nc")
        #expect(d.ranges.map(\.0) == [.same, .removed, .added])
        #expect(d.ranges.map(\.1) == [NSRange(location: 0, length: 2), NSRange(location: 2, length: 2), NSRange(location: 4, length: 1)])
        let s = InlineEdit.display(InlineEdit.streaming(old: "old\n", partial: "ne"), trailingNewline: true)
        #expect(s.text == "old\nne\n")
    }

    /// Applying the diff's same+added lines gives the new text; same+removed gives the old.
    @Test func diffRoundTripsOnRandomInput() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let pool = ["a", "b", "c", "", "  d"]
            let old = (0..<Int.random(in: 0...8, using: &rng)).map { _ in pool.randomElement(using: &rng)! }
            let new = (0..<Int.random(in: 0...8, using: &rng)).map { _ in pool.randomElement(using: &rng)! }
            let segs = InlineEdit.diff(old: old.map { $0 + "\n" }.joined(), new: new.map { $0 + "\n" }.joined())
            #expect(segs.filter { $0.kind != .added }.flatMap(\.lines) == old)
            #expect(segs.filter { $0.kind != .removed }.flatMap(\.lines) == new)
        }
    }

    @Test func demoProviderAnswersInlineEdits() async throws {
        let c = InlineEdit.Context(path: "src/main.py", language: "Python", before: "", target: "    return a - b\n", after: "")
        let req = InlineEdit.request(model: "demo", context: c, rounds: [], instruction: "fix the sign")
        var reply = ""
        for try await e in DemoProvider(chunkDelay: .zero).stream(req) { if case .textDelta(let t) = e { reply += t } }
        #expect(reply == "    # Kaimara demo: fix the sign\n    return a - b\n")
        #expect(InlineEdit.clean(reply, original: c.target) == reply)
    }
}

@Suite struct ChangeMarksTests {
    func hunk(_ diff: String) -> Hunk {
        DiffParser.parse("diff --git a/f b/f\n--- a/f\n+++ b/f\n" + diff).first!.hunks.first!
    }

    @Test func replacementPutsGhostAboveTheNewLine() {
        // old: a b c   new: a B c
        let m = ChangeMarks(hunk: hunk("@@ -1,3 +1,3 @@\n a\n-b\n+B\n c\n"))
        #expect(m.addedLines == [2])
        #expect(m.ghosts == [.init(anchorLine: 2, lines: ["b"])])
        #expect(m.firstLine == 2)
    }

    @Test func pureDeletionAnchorsAtTheFollowingLine() {
        // old: a b c d   new: a d  (b, c removed)
        let m = ChangeMarks(hunk: hunk("@@ -1,4 +1,2 @@\n a\n-b\n-c\n d\n"))
        #expect(m.addedLines.isEmpty)
        #expect(m.ghosts == [.init(anchorLine: 2, lines: ["b", "c"])])
    }

    @Test func deletionWithoutContextUsesTheHeader() {
        // Lines 3-4 removed after new line 2, zero context.
        let m = ChangeMarks(hunk: hunk("@@ -3,2 +2,0 @@\n-x\n-y\n"))
        #expect(m.ghosts == [.init(anchorLine: 3, lines: ["x", "y"])])
    }

    @Test func deletionAtEndOfFile() {
        // old: a b   new: a
        let m = ChangeMarks(hunk: hunk("@@ -1,2 +1 @@\n a\n-b\n"))
        #expect(m.ghosts == [.init(anchorLine: 2, lines: ["b"])])
    }

    @Test func insertionsOnly() {
        let m = ChangeMarks(hunk: hunk("@@ -1,2 +1,4 @@\n a\n+x\n+y\n b\n"))
        #expect(m.addedLines == [2, 3])
        #expect(m.ghosts.isEmpty)
    }

    @Test func newFile() {
        let m = ChangeMarks(hunk: hunk("@@ -0,0 +1,2 @@\n+one\n+two\n"))
        #expect(m.addedLines == [1, 2])
        #expect(m.ghosts.isEmpty)
    }
}

@Suite struct EditorContextTests {
    @Test func rendersSelectionWithLineNumbers() {
        let c = EditorContext(activeFile: "src/a.swift", language: "Swift", caretLine: 11,
                              selection: ("let x = 1\nlet y = 2\n", 10), openFiles: ["src/a.swift", "README.md"],
                              changes: ["M src/a.swift"])
        let r = c.rendered()
        #expect(r.hasPrefix("<context>\nThe user is looking at src/a.swift (Swift), caret on line 11."))
        #expect(r.contains("Selected lines 10-11:\n    10\tlet x = 1\n    11\tlet y = 2\n"))
        #expect(r.contains("Other open tabs: README.md\n"))
        #expect(r.contains("Uncommitted changes: M src/a.swift\n</context>"))
        #expect(c.summary == "a.swift:10–11 · 1 changed file")
    }

    @Test func messageRoundTrips() {
        let c = EditorContext(activeFile: "a.py", caretLine: 3, excerpt: ("x\ny\n", 2))
        let m = c.message("fix this")
        #expect(m.hasSuffix("</context>\n\nfix this"))
        #expect(m.contains("Lines 2-3 around the caret:"))
        #expect(EditorContext.stripped(m) == "fix this")
        #expect(EditorContext.stripped("plain") == "plain")
        #expect(EditorContext().message("hi") == "hi")
    }

    @Test func capsLongCode() {
        let long = (1...2000).map { "line \($0) with some text" }.joined(separator: "\n")
        let r = EditorContext(activeFile: "big.txt", selection: (long, 1)).rendered()
        #expect(r.count < EditorContext.maxCodeCharacters + 1000)
        #expect(r.contains("more lines)"))
    }

    @Test func demoIgnoresTheContextBlock() async throws {
        // The README-note demo must not pick a file just because the context names it.
        let ctx = EditorContext(activeFile: "src/main.py", openFiles: ["src/main.py"])
        let req = ChatRequest(model: "demo", messages: [
            .user(ctx.message("Add a note")),
            .init(role: .assistant, content: [.toolUse(ToolCall(id: "1", name: "list_files", input: .object([:])))]),
            .init(role: .user, content: [.toolResult(ToolResult(toolCallId: "1", toolName: "list_files", content: "README.md\nsrc/main.py"))]),
        ])
        let step = DemoProvider.nextStep(for: req)
        #expect(step.call?.input["path"]?.stringValue == "README.md")
    }
}

@Suite struct EditorContextTerminalTests {
    @Test func rendersTheTerminalTail() {
        let out = (1...100).map { "line \($0)" }.joined(separator: "\n")
        let c = EditorContext(terminal: ("zsh", out))
        #expect(!c.isEmpty)
        #expect(c.summary == "terminal")
        let r = c.rendered()
        #expect(r.contains("Last lines in the user's terminal (zsh):\nline 61\n"))
        #expect(r.hasSuffix("line 100\n</context>"))
        #expect(!r.contains("line 60\n"))
    }

    @Test func demoRunsCommandsOnRequest() {
        let req = ChatRequest(model: "demo", messages: [.user("run swift test")])
        let step = DemoProvider.nextStep(for: req)
        #expect(step.call?.name == "run_command")
        #expect(step.call?.input["command"]?.stringValue == "swift test")
    }
}

@Suite struct CompletionTests {
    func ctx(_ prefix: String, _ suffix: String = "\n") -> Completion.Context {
        Completion.Context(path: "a.swift", language: "Swift", prefix: prefix, suffix: suffix)
    }

    @Test func suggestsOnlyAtLineEnds() {
        let t = "let a = foo(\n    \nb\n\n" as NSString
        #expect(Completion.shouldSuggest(text: t, caret: 12))           // end of "let a = foo("
        #expect(!Completion.shouldSuggest(text: t, caret: 4))           // mid-line
        #expect(Completion.shouldSuggest(text: t, caret: 17))           // indented fresh line under code
        #expect(!Completion.shouldSuggest(text: t, caret: 21))          // blank line under a blank line
        #expect(!Completion.shouldSuggest(text: "" as NSString, caret: 0))
        #expect(Completion.shouldSuggest(text: "x)  " as NSString, caret: 2))   // only spaces after
        #expect(!Completion.shouldSuggest(text: "f()" as NSString, caret: 2))
    }

    @Test func contextCutsAtLines() {
        let t = (1...50).map { "line \($0)" }.joined(separator: "\n") as NSString
        let caret = t.range(of: "line 25").location + 7
        let c = Completion.context(text: t, caret: caret, path: "f", language: "Plain Text", maxBefore: 30, maxAfter: 20)
        #expect(c.prefix.hasSuffix("line 25"))
        #expect(c.prefix.hasPrefix("line "))
        #expect(c.linePrefix == "line 25")
        #expect(c.suffix.hasPrefix("\nline 26"))
        #expect(c.suffix.hasSuffix("\n"))
    }

    @Test func cleanMakesRepliesInsertable() {
        let c = ctx("func f() {\n    let total = ", "\n}\n")
        #expect(Completion.clean("xs.reduce(0, +)", context: c) == "xs.reduce(0, +)")
        // Echo of the typed line, fences, trailing blank lines.
        #expect(Completion.clean("```swift\n    let total = xs.reduce(0, +)\n```\n", context: c) == "xs.reduce(0, +)")
        #expect(Completion.clean("let total = 1\n\n", context: c) == "1")
        // A closing brace that is already after the caret.
        #expect(Completion.clean("0\n    return total\n}", context: c) == "0\n    return total")
        #expect(Completion.clean("  \n\n", context: c) == "")
        // Indentation already typed on a fresh line is not repeated.
        let fresh = ctx("if x {\n    ", "\n}")
        #expect(Completion.clean("    print(x)", context: fresh) == "print(x)")
        // Long replies are cut.
        let long = (1...20).map { "l\($0)" }.joined(separator: "\n")
        #expect(Completion.clean(long, context: ctx("a")).components(separatedBy: "\n").count == Completion.maxLines)
    }

    @Test func requestAndDemo() async throws {
        let c = ctx("let a = 1\n", "\n")
        let r = Completion.request(model: "demo", context: c)
        #expect(r.system?.hasPrefix(Completion.marker) == true)
        #expect(r.messages[0].text.contains("<before_cursor>\nlet a = 1\n</before_cursor>"))
        var reply = ""
        for try await e in DemoProvider(chunkDelay: .zero).stream(r) { if case .textDelta(let t) = e { reply += t } }
        #expect(Completion.clean(reply, context: c) == "// Suggested by the offline demo.\n// Tab accepts, Esc dismisses.")
        #expect(ProviderConfig.defaults.first { $0.kind == .anthropic }?.autocompleteModel == "claude-haiku-5-5")
        #expect(ProviderConfig.defaults.first { $0.kind == .claudeCode }?.autocompleteModel == nil)
    }
}

@Suite struct MentionsTests {
    @Test func parsesPathsAndLineRanges() {
        let m = Mentions.parse("look at @src/a.swift:10-12 and @README.md, also @src/a.swift:10-12 not me@x.com (@b.py:7)")
        #expect(m == [.init(path: "src/a.swift", lines: 10...12), .init(path: "README.md"), .init(path: "b.py", lines: 7...7)])
        #expect(m[0].token == "@src/a.swift:10-12" && m[2].token == "@b.py:7")
    }

    @Test func attachesReadableFilesOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-mention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "one\ntwo\nthree\n".write(to: dir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let ws = Workspace(root: dir)
        let a = Mentions.attachments(for: Mentions.parse("@f.txt:2-3 @missing.txt @../etc/passwd"), in: ws)
        #expect(a == [.init(path: "f.txt", firstLine: 2, text: "two\nthree")])
        let r = EditorContext(attachments: a).rendered()
        #expect(r.contains("<file path=\"f.txt\" lines=\"2-3\">\n     2\ttwo\n     3\tthree\n</file>"))
        #expect(EditorContext(attachments: a).summary == "1 attached file")
    }
}

@Suite struct ReplyTextTests {
    @Test func splitsProseAndCode() {
        let s = "Here:\n```swift\nlet a = 1\n```\nDone.\n```py\nprint(1"
        #expect(ReplyText.segments(s) == [
            .text("Here:"), .code(language: "swift", code: "let a = 1"), .text("Done."), .code(language: "py", code: "print(1"),
        ])
        #expect(ReplyText.segments("plain") == [.text("plain")])
    }
}
