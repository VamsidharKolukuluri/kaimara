import Foundation
import Testing
@testable import Agent
@testable import Providers

@Suite struct TerminalTextTests {
    @Test func stripsEscapesAndAppliesCarriageReturns() {
        #expect(TerminalText.plain("\u{1B}[1;32mok\u{1B}[0m done\r\n") == "ok done\n")
        // A progress bar keeps only its last state.
        #expect(TerminalText.plain("10%\r50%\r100%\n") == "100%\n")
        // Shorter text after \r overwrites only what it covers, unless the line is erased.
        #expect(TerminalText.plain("abcdef\rxy\n") == "xycdef\n")
        #expect(TerminalText.plain("abcdef\r\u{1B}[Kxy\n") == "xy\n")
        #expect(TerminalText.plain("abc\u{08}\u{08}X\n") == "aXc\n")
        // OSC titles and hyperlinks vanish; their text stays.
        #expect(TerminalText.plain("\u{1B}]0;title\u{07}hi \u{1B}]8;;https://x\u{1B}\\link\u{1B}]8;;\u{1B}\\\n") == "hi link\n")
        #expect(TerminalText.plain("no newline") == "no newline\n")
        #expect(TerminalText.plain("") == "")
        #expect(TerminalText.plain("a\u{1B}(Bb\u{07}\n") == "ab\n")
    }

    @Test func exitCodes() {
        #expect(PTYProcess.exitCode(0) == 0)
        #expect(PTYProcess.exitCode(3 << 8) == 3)
        #expect(PTYProcess.exitCode(Int32(SIGTERM)) == 128 + SIGTERM)
    }
}

@Suite(.serialized) struct PTYCommandTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-pty-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

    @Test func runsInATerminalAndCapturesOutput() async throws {
        let r = try await PTYCommand.run("test -t 1 && echo tty; pwd; echo err >&2; exit 3", in: dir, timeout: 20)
        #expect(r.status == 3)
        #expect(!r.timedOut && !r.stopped)
        let lines = r.output.split(separator: "\n").map(String.init)
        #expect(lines.first == "tty")
        #expect(lines.contains { $0.hasSuffix(dir.lastPathComponent) })
        #expect(lines.contains("err"))
    }

    @Test func noPagerAndColourTerm() async throws {
        let r = try await PTYCommand.run("echo $TERM $PAGER $GIT_PAGER", in: dir, timeout: 20)
        #expect(r.output == "xterm-256color cat cat\n")
    }

    @Test func forwardsInput() async throws {
        let box = Box()
        let task = Task {
            try await PTYCommand.run("read -r answer; echo got:$answer", in: dir, timeout: 20, started: { box.set($0) })
        }
        for _ in 0..<100 where box.get() == nil { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        box.get()?.write(Array("yes\r".utf8))
        let r = try await task.value
        #expect(r.status == 0)
        #expect(r.output.contains("got:yes"))
    }

    @Test func timesOut() async throws {
        let start = Date()
        let r = try await PTYCommand.run("echo start; sleep 30", in: dir, timeout: 0.5)
        #expect(r.timedOut)
        #expect(r.status == 124)
        #expect(r.output.hasPrefix("start"))
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func cancellingStopsTheCommand() async throws {
        let task = Task { try await PTYCommand.run("sleep 30", in: dir, timeout: 60) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let r = try await task.value
        #expect(r.stopped)
        #expect(r.status != 0)
    }

    @Test func backgroundJobDoesNotHang() async throws {
        let start = Date()
        let r = try await PTYCommand.run("(sleep 20 &) ; echo bye", in: dir, timeout: 30)
        #expect(r.status == 0)
        #expect(r.output.contains("bye"))
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func toolFormatsTheResult() async throws {
        let tool = RunCommandTool(timeout: 20, runner: PTYRunnerForTests())
        let call = ToolCall(id: "1", name: "run_command", input: .object(["command": .string("printf '\\033[31mred\\033[0m\\n'; exit 1")]))
        let out = await tool.run(call, workspace: Workspace(root: dir), approval: AutoApproval(allow: true))
        #expect(out.isError)
        #expect(out.content == "exit status: 1\noutput:\nred\n")
        let quiet = await tool.run(ToolCall(id: "2", name: "run_command", input: .object(["command": .string("true")])),
                                   workspace: Workspace(root: dir), approval: AutoApproval(allow: true))
        #expect(quiet.content == "exit status: 0\n(no output)\n")
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock(); private var p: PTYProcess?
        func set(_ v: PTYProcess) { lock.lock(); p = v; lock.unlock() }
        func get() -> PTYProcess? { lock.lock(); defer { lock.unlock() }; return p }
    }

    struct PTYRunnerForTests: CommandRunner {
        func run(_ command: String, in root: URL, timeout: TimeInterval) async throws -> CommandResult {
            try await PTYCommand.run(command, in: root, timeout: timeout)
        }
    }
}
