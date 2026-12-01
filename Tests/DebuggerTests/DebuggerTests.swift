import Foundation
import Testing
@testable import Debugger

@Suite struct DAPFramerTests {
    @Test func messagesSplitAcrossReadsAreJoined() {
        var f = DAPFramer()
        let a = DAPFramer.frame(["type": "event", "event": "stopped"])
        let b = DAPFramer.frame(["type": "event", "event": "output", "body": ["output": "héllo\r\n\r\n"]])
        let all = a + b
        var got: [Data] = []
        for chunk in stride(from: 0, to: all.count, by: 7) {
            got += f.append(all.subdata(in: chunk..<min(chunk + 7, all.count)))
        }
        #expect(got.count == 2)
        #expect(JSON.parse(got[0])?["event"].string == "stopped")
        #expect(JSON.parse(got[1])?["body"]["output"].string == "héllo\r\n\r\n")
    }

    @Test func severalMessagesInOneReadAllArrive() {
        var f = DAPFramer()
        let one = DAPFramer.frame(["seq": 1])
        #expect(f.append(one + one + one).count == 3)
    }

    @Test func jsonKeepsBooleansAndNumbersApart() {
        let j = JSON.parse(Data(#"{"a":true,"b":1,"c":[1.5,"x",null]}"#.utf8))
        #expect(j?["a"].bool == true && j?["a"].int == nil)
        #expect(j?["b"].int == 1 && j?["b"].bool == nil)
        #expect(j?["c"].array.count == 3 && j?["missing"]["deeper"].string == nil)
        let back = JSON.parse((["n": 3, "t": true, "s": "x"] as JSON).data)
        #expect(back == ["n": 3, "t": true, "s": "x"])
    }
}

/// Against the real LLDB adapter: a C program is built, stopped at a
/// breakpoint, stepped, and run to its end. Skipped where lldb-dap is absent.
private let lldbAdapter = DebugAdapters.lldb()

@Suite(.serialized) @MainActor struct LLDBSessionTests {

    static let source = """
    #include <stdio.h>
    struct point { int x; int y; };
    static int twice(int n) {
        int r = n * 2;
        return r;
    }
    int main(void) {
        struct point p = { 3, 4 };
        int total = 0;
        total = twice(p.x);
        total += p.y;
        printf("total %d\\n", total);
        return total == 10 ? 5 : 1;
    }
    """

    private func build() throws -> (dir: URL, source: String, program: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-debug-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = dir.appendingPathComponent("demo.c")
        try Self.source.write(to: src, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        p.arguments = ["-g", "-O0", src.path, "-o", dir.appendingPathComponent("demo").path]
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        return (dir, src.path, dir.appendingPathComponent("demo").path)
    }

    private func wait(_ seconds: Double = 20, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return cond()
    }

    @Test(.enabled(if: lldbAdapter != nil)) func breakStepInspectAndFinish() async throws {
        let (dir, source, program) = try build()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = DebugSession()
        var output = "", places: [Int] = [], exit: Int?? = nil
        s.onOutput = { category, text in if category == "stdout" { output += text } }
        s.onLocation = { _, line in places.append(line) }
        s.onEnd = { exit = $0 }
        await s.start(DebugLaunch(engine: .lldb, adapter: lldbAdapter!, program: program, directory: dir.path),
                      breakpoints: [source: [10]])
        #expect(s.problem == nil)
        #expect(await wait { s.isStopped && !s.scopes.isEmpty })
        #expect(s.state == .stopped("breakpoint"))
        #expect(s.frames.first?.name.contains("main") == true && s.frames.first?.line == 10)
        #expect(places.last == 10)

        // Locals of main, and a struct whose fields open on request.
        let locals = try #require(s.scopes.first)
        #expect(locals.isExpanded)
        let total = try #require(locals.children?.first { $0.name == "total" })
        #expect(total.value == "0" && !total.changed)
        let p = try #require(locals.children?.first { $0.name == "p" })
        #expect(p.reference != 0 && p.children == nil)
        await s.toggle(p)
        #expect(p.children?.map(\.name) == ["x", "y"] && p.children?.map(\.value) == ["3", "4"])

        // Step into the call, then out and over: the value that changed is marked, the open struct stays open.
        s.stepInto()
        #expect(await wait { s.isStopped && s.frames.first?.name.contains("twice") == true && !s.scopes.isEmpty })
        #expect(s.frames.count >= 2 && s.scopes.first?.children?.contains { $0.name == "n" && $0.value == "3" } == true)
        s.stepOut()
        #expect(await wait { s.isStopped && s.frames.first?.name.contains("main") == true })
        s.stepOver()
        #expect(await wait { s.isStopped && s.frames.first?.line == 11 && s.scopes.first?.children != nil })
        let after = try #require(s.scopes.first?.children?.first { $0.name == "total" })
        #expect(after.value == "6" && after.changed)
        let pAfter = try #require(s.scopes.first?.children?.first { $0.name == "p" })
        #expect(pAfter.isExpanded && pAfter.children?.count == 2 && pAfter.children?.allSatisfy { !$0.changed } == true)
        #expect(await s.evaluate("total + 1").contains("7"))

        // A breakpoint added while paused is honoured; then the program runs out.
        s.setBreakpoints([10, 12], path: source)
        s.resume()
        #expect(await wait { s.isStopped && s.frames.first?.line == 12 })
        s.resume()
        #expect(await wait { s.state == .ended })
        #expect(output.contains("total 10"))
        #expect(exit == .some(5))
    }

    @Test(.enabled(if: lldbAdapter != nil)) func theProgramReadsItsInputFromAFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-debug-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("echo.c")
        try "#include <stdio.h>\nint main(void){ int a, b; if (scanf(\"%d %d\", &a, &b) == 2) printf(\"sum %d\\n\", a + b); else printf(\"no input\\n\"); return 0; }\n".write(to: src, atomically: true, encoding: .utf8)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        p.arguments = ["-g", src.path, "-o", dir.appendingPathComponent("echo").path]
        try p.run(); p.waitUntilExit()
        let input = dir.appendingPathComponent("in.txt")
        try "20 22\n".write(to: input, atomically: true, encoding: .utf8)
        let s = DebugSession()
        var output = ""
        s.onOutput = { category, text in if category == "stdout" { output += text } }
        var launch = DebugLaunch(engine: .lldb, adapter: lldbAdapter!, program: dir.appendingPathComponent("echo").path, directory: dir.path)
        launch.stdinPath = input.path
        await s.start(launch, breakpoints: [src.path: [2]])
        #expect(await wait { s.isStopped }, "breakpoints still work when the launch is spelled out")
        s.resume()
        #expect(await wait { s.state == .ended })
        #expect(output.contains("sum 42"))
    }

    @Test(.enabled(if: lldbAdapter != nil)) func aProgramThatIsNotThereIsExplained() async {
        let s = DebugSession()
        await s.start(DebugLaunch(engine: .lldb, adapter: lldbAdapter!, program: "/no/such/program", directory: "/tmp"), breakpoints: [:])
        #expect(s.state == .ended && s.problem != nil)
    }

    @Test(.enabled(if: lldbAdapter != nil)) func stoppingEndsARunningProgram() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-debug-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("spin.c")
        try "#include <unistd.h>\nint main(void){ for(;;) sleep(1); }\n".write(to: src, atomically: true, encoding: .utf8)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        p.arguments = ["-g", src.path, "-o", dir.appendingPathComponent("spin").path]
        try p.run(); p.waitUntilExit()
        let s = DebugSession()
        await s.start(DebugLaunch(engine: .lldb, adapter: lldbAdapter!, program: dir.appendingPathComponent("spin").path, directory: dir.path), breakpoints: [:])
        #expect(s.state == .running)
        s.pause()
        #expect(await wait { s.isStopped })
        await s.stop()
        #expect(s.state == .ended && s.frames.isEmpty)
    }
}

@Suite struct InlineValuesTests {
    @Test func identifiersSkipStringsCommentsAndMembers() {
        #expect(InlineValues.identifiers(in: #"    total += p.x + n; // not this"#) == ["total", "p", "n"])
        #expect(InlineValues.identifiers(in: #"    printf("total %d \" n\n", total);"#) == ["printf", "total"])
        #expect(InlineValues.identifiers(in: "    area = w * h  # width") == ["area", "w", "h"])
        #expect(InlineValues.identifiers(in: "#include <stdio.h>") == [])
        #expect(InlineValues.identifiers(in: "    q->next = 3 * x2;") == ["q", "x2"])
    }

    @Test func valuesGoOnTheLinesOfTheFunctionSoFar() {
        let lines = [
            "static int twice(int n) {",
            "    int r = n * 2;",
            "    return r;",
            "}",
            "int main(void) {",
            "    int total = 0;",
            "    int n = 9;",
            "    total = twice(n);",
            "    return total;",
            "}",
        ]
        let notes = InlineValues.notes(lines: lines, pausedLine: 8, values: ["total": "0", "n": "9", "r": "1"])
        #expect(notes == [6: "total = 0", 7: "n = 9", 8: "total = 0   n = 9"])
        // Nothing above the function it is in, nothing below the paused line.
        #expect(notes[2] == nil && notes[9] == nil)
    }

    @Test func aScriptsTopLevelLooksAFewLinesUpAndLongValuesAreCut() {
        let lines = ["xs = [1, 2, 3]", "total = sum(xs)", "print(total)"]
        let notes = InlineValues.notes(lines: lines, pausedLine: 3, values: ["xs": String(repeating: "9", count: 80), "total": "6"], maxValueLength: 10)
        #expect(notes[1] == "xs = 999999999…" && notes[2] == "total = 6   xs = 999999999…" && notes[3] == "total = 6")
    }

    @Test func aBareAddressGoesAfterTheValuesThatSayMore() {
        let notes = InlineValues.notes(lines: ["int f(int *scores, int i) {", "    total += scores[i];"], pausedLine: 2,
                                       values: ["scores": "0x000000016fdfe990", "i": "1", "total": "0"])
        #expect(notes[2] == "total = 0   i = 1   scores = 0x000000016fdfe990")
    }
}

@Suite(.serialized) @MainActor struct LLDBConditionTests {
    private func wait(_ seconds: Double = 20, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return cond()
    }

    @Test(.enabled(if: lldbAdapter != nil)) func aConditionStopsOnlyWhenItHoldsAndWatchesFollow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-debug-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("loop.c")
        try "#include <stdio.h>\nint main(void) {\n    int sum = 0;\n    for (int i = 0; i < 10; i++) {\n        sum += i;\n    }\n    printf(\"%d\\n\", sum);\n    return 0;\n}\n".write(to: src, atomically: true, encoding: .utf8)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        p.arguments = ["-g", "-O0", src.path, "-o", dir.appendingPathComponent("loop").path]
        try p.run(); p.waitUntilExit()
        let s = DebugSession()
        s.watches = ["sum * 2", "no_such_thing"]
        await s.start(DebugLaunch(engine: .lldb, adapter: lldbAdapter!, program: dir.appendingPathComponent("loop").path, directory: dir.path),
                      breakpoints: [src.path: [DebugBreakpoint(line: 5, condition: "i == 7")]])
        #expect(await wait { s.isStopped && s.watchValues.count == 2 })
        #expect(s.localValues["i"] == "7" && s.localValues["sum"] == "21")
        #expect(s.watchValues["sum * 2"]?.value == "42" && s.watchValues["sum * 2"]?.failed == false)
        #expect(s.watchValues["no_such_thing"]?.failed == true)
        s.stepOver()
        #expect(await wait { s.isStopped && s.watchValues["sum * 2"]?.value == "56" })
        #expect(s.watchValues["sum * 2"]?.changed == true)
        // A watch added while paused is evaluated at once.
        s.watches.append("i + 100")
        #expect(await wait { s.watchValues["i + 100"]?.value == "107" })
        s.resume()
        #expect(await wait { s.state == .ended }, "the condition holds once, so the loop is not stopped again")
    }
}
