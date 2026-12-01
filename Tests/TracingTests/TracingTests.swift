import Foundation
import Testing
@testable import Tracing

private let lldb = TraceTools.lldb()
private let systemPython: String? = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") && lldb != nil ? "/usr/bin/python3" : nil
private let jdk: String? = ["/opt/homebrew/opt/openjdk/bin", "/usr/local/opt/openjdk/bin"].first { FileManager.default.isExecutableFile(atPath: $0 + "/javac") }

/// The tracers run for real: each language's program is traced to its end.
@Suite(.serialized) struct TracerTests {
    let dir = FileManager.default.temporaryDirectory
    let support = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-trace-support")
    var tools: TraceTools { TraceTools(python: systemPython, lldbPython: lldb?.python, lldbModules: lldb?.modules, jdkBin: jdk) }

    private func state(_ trace: Trace, step: Int) throws -> [String: Any] {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(trace.json.utf8)) as? [String: Any])
        let steps = try #require(object["steps"] as? [[String: Any]])
        return try #require(steps[step < 0 ? steps.count + step : step]["state"] as? [String: Any])
    }

    @Test func theViewerPageIsBundled() {
        let html = Tracer.viewerHTML()
        #expect(html.contains("window.kaimaraLoad") && html.contains("function drawArrows") && html.contains("id=\"stack\""))
    }

    @Test func languagesAreKnownByExtension() {
        #expect(TraceLanguage.of(URL(fileURLWithPath: "/a/b.CPP")) == .cpp)
        #expect(TraceLanguage.of(URL(fileURLWithPath: "/a/b.c")) == .c)
        #expect(TraceLanguage.of(URL(fileURLWithPath: "/a/b.py")) == .python)
        #expect(TraceLanguage.of(URL(fileURLWithPath: "/a/Main.java")) == .java)
        #expect(TraceLanguage.of(URL(fileURLWithPath: "/a/b.rs")) == nil)
    }

    @Test(.enabled(if: systemPython != nil)) func pythonIsTracedLineByLineWithItsHeap() async throws {
        let code = "def twice(xs):\n    xs.append(xs[0] * 2)\n    return xs\n\nnums = [int(input())]\nsame = twice(nums)\nprint(same)\n"
        let trace = try await Tracer.trace(code: code, fileName: "walk.py", language: .python, stdin: "21\n", directory: dir, support: support, tools: tools).get()
        #expect(trace.steps.count >= 6 && !trace.truncated)
        #expect(trace.steps.map(\.line).contains(2) && !trace.steps.contains { $0.crash })
        // Inside the call: two frames, and a list on the heap that both names point at.
        let inside = try #require(trace.steps.firstIndex { $0.line == 2 })
        let s = try state(trace, step: inside)
        #expect((s["stack"] as? [[String: Any]])?.count == 2)
        #expect(((s["heap"] as? [[String: Any]])?.first?["title"] as? String)?.contains("list") == true)
        #expect((try state(trace, step: -1)["out"] as? String) == "[21, 42]\n")
    }

    @Test(.enabled(if: systemPython != nil)) func aPythonErrorIsTheLastStepAndASyntaxErrorIsACompileFailure() async throws {
        let crash = try await Tracer.trace(code: "x = 1\ny = x / 0\n", fileName: "bad.py", language: .python, stdin: "", directory: dir, support: support, tools: tools).get()
        #expect(crash.steps.last?.crash == true && crash.steps.last?.line == 2)
        let syntax = await Tracer.trace(code: "def (:\n", fileName: "bad.py", language: .python, stdin: "", directory: dir, support: support, tools: tools)
        guard case .failure(let f) = syntax else { Issue.record("expected a failure"); return }
        #expect(f.stage == "compile" && f.message.contains("bad.py:1") && f.message.contains("SyntaxError"))
    }

    @Test(.enabled(if: systemPython != nil)) func anEndlessProgramStopsAtTheStepLimit() async throws {
        let trace = try await Tracer.trace(code: "i = 0\nwhile True:\n    i += 1\n", fileName: "loop.py", language: .python, stdin: "", directory: dir, support: support, tools: tools, maxSteps: 50).get()
        #expect(trace.truncated && trace.steps.count == 50)
    }

    @Test(.enabled(if: systemPython != nil)) func aProgramThatNeverFinishesAStepIsTimedOut() async {
        let r = await Tracer.trace(code: "import time\ntime.sleep(30)\n", fileName: "slow.py", language: .python, stdin: "", directory: dir, support: support, tools: tools, timeout: 1.5)
        guard case .failure(let f) = r else { Issue.record("expected a timeout"); return }
        #expect(f.stage == "timeout")
    }

    @Test(.enabled(if: lldb != nil)) func cppIsTracedWithVectorsOnTheHeap() async throws {
        let code = """
        #include <iostream>
        #include <vector>
        int sum(const std::vector<int>& v) {
            int t = 0;
            for (int x : v) t += x;
            return t;
        }
        int main() {
            int n;
            std::cin >> n;
            std::vector<int> v = {n, 2, 3};
            std::cout << sum(v) << "\\n";
            return 0;
        }
        """
        let trace = try await Tracer.trace(code: code, fileName: "sum.cpp", language: .cpp, stdin: "5\n", directory: dir, support: support, tools: tools).get()
        #expect(trace.steps.count > 8 && trace.steps.map(\.line).contains(5))
        let inside = try #require(trace.steps.firstIndex { $0.line == 5 })
        let s = try state(trace, step: inside)
        #expect((s["stack"] as? [[String: Any]])?.count == 2)
        #expect((s["heap"] as? [[String: Any]])?.contains { ($0["cells"] as? [Any])?.count == 3 } == true)
        #expect((try state(trace, step: -1)["out"] as? String)?.contains("10") == true)
    }

    @Test(.enabled(if: lldb != nil)) func aCompileErrorNamesTheUsersFile() async {
        let r = await Tracer.trace(code: "int main() { return missing; }\n", fileName: "oops.cpp", language: .cpp, stdin: "", directory: dir, support: support, tools: tools)
        guard case .failure(let f) = r else { Issue.record("expected a compile failure"); return }
        #expect(f.stage == "compile" && f.message.contains("oops.cpp") && f.message.contains("missing") && !f.message.contains("kaimara-trace-"))
    }

    @Test(.enabled(if: lldb != nil)) func plainCIsTraced() async throws {
        let code = "#include <stdio.h>\nint main(void) {\n    int a[3] = {1, 2, 3};\n    int t = 0;\n    for (int i = 0; i < 3; i++) t += a[i];\n    printf(\"%d\\n\", t);\n    return 0;\n}\n"
        let trace = try await Tracer.trace(code: code, fileName: "sum.c", language: .c, stdin: "", directory: dir, support: support, tools: tools).get()
        #expect(trace.steps.count > 5)
        #expect((try state(trace, step: -1)["out"] as? String) == "6\n")
    }

    @Test(.enabled(if: jdk != nil && lldb != nil)) func javaIsTraced() async throws {
        let code = "import java.util.*;\npublic class Main {\n    public static void main(String[] args) {\n        List<Integer> xs = new ArrayList<>();\n        xs.add(4);\n        xs.add(5);\n        System.out.println(xs.get(0) + xs.get(1));\n    }\n}\n"
        let trace = try await Tracer.trace(code: code, fileName: "Main.java", language: .java, stdin: "", directory: dir, support: support, tools: tools, timeout: 120).get()
        #expect(trace.steps.count >= 4)
        #expect((try state(trace, step: -1)["out"] as? String)?.contains("9") == true)
    }

    @Test func aMissingToolIsASetupFailure() async {
        let r = await Tracer.trace(code: "x = 1\n", fileName: "a.py", language: .python, stdin: "", directory: dir, support: support, tools: TraceTools())
        guard case .failure(let f) = r else { Issue.record("expected a setup failure"); return }
        #expect(f.stage == "setup")
    }
}
