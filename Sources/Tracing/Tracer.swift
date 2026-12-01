import Foundation

/// Languages whose whole run can be recorded and replayed.
public enum TraceLanguage: String, Sendable, Equatable {
    case cpp, c, python, java

    public static func of(_ url: URL) -> TraceLanguage? {
        switch url.pathExtension.lowercased() {
        case "cpp", "cc", "cxx", "c++", "cp": .cpp
        case "c": .c
        case "py", "pyw": .python
        case "java": .java
        default: nil
        }
    }

    /// What the program reads its input with, for the input box's label.
    public var inputName: String {
        switch self {
        case .cpp: "std::cin"
        case .c: "scanf"
        case .python: "input()"
        case .java: "Scanner"
        }
    }
}

public struct TraceStep: Sendable, Equatable {
    /// The line that ran in this step (1-based).
    public let line: Int
    public let crash: Bool
}

/// A recorded run: one step per line executed, each with the stack, the
/// heap and a note. `json` is the tracer's whole output, which the viewer draws.
public struct Trace: Sendable, Equatable {
    public let json: String
    public let steps: [TraceStep]
    /// The run was longer than the step limit; the trace stops there.
    public let truncated: Bool
}

public struct TraceFailure: Error, Sendable, Equatable {
    /// "compile", "timeout", "setup" (a tool is missing) or "tracer".
    public let stage: String
    public let message: String
    public init(stage: String, message: String) { self.stage = stage; self.message = message }
}

/// The programs a trace needs, found by the app (they depend on the user's setup).
public struct TraceTools: Sendable, Equatable {
    /// The Python that runs the user's program (Python traces).
    public var python: String?
    /// The Python LLDB was built for, and LLDB's module path for it (C and C++ traces).
    public var lldbPython: String?
    public var lldbModules: String?
    /// The `bin` folder of a JDK (Java traces).
    public var jdkBin: String?
    public init(python: String? = nil, lldbPython: String? = nil, lldbModules: String? = nil, jdkBin: String? = nil) {
        self.python = python; self.lldbPython = lldbPython; self.lldbModules = lldbModules; self.jdkBin = jdkBin
    }

    /// LLDB's own Python and module path, from the active developer tools.
    public static func lldb() -> (python: String, modules: String)? {
        guard let lldb = run("/usr/bin/xcrun", ["-f", "lldb"]), FileManager.default.isExecutableFile(atPath: lldb),
              let modules = run(lldb, ["-P"]), FileManager.default.fileExists(atPath: modules) else { return nil }
        let python = (lldb as NSString).deletingLastPathComponent + "/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { return nil }
        return (python, modules)
    }

    private static func run(_ tool: String, _ args: [String]) -> String? {
        let p = Process(); let out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = out; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return p.terminationStatus == 0 && !s.isEmpty ? s : nil
    }
}

public enum Tracer {
    /// The page that draws a trace (stack, heap, arrows, explanations).
    public static func viewerHTML() -> String {
        Bundle.module.url(forResource: "viewer", withExtension: "html").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    static var tracers: URL { Bundle.module.resourceURL!.appendingPathComponent("Tracers") }

    /// Runs `code` to its end (or `maxSteps`) under the language's tracer and
    /// returns every step. `directory` is the program's working directory;
    /// `support` is a writable folder for the tracers' own build products.
    public static func trace(code: String, fileName: String, language: TraceLanguage, stdin: String, directory: URL,
                             support: URL, tools: TraceTools, maxSteps: Int = 1000, timeout: TimeInterval = 60) async -> Result<Trace, TraceFailure> {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-trace-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let internalName: String
            let executable: String
            var arguments: [String]
            var environment = ProcessInfo.processInfo.environment
            let input = work.appendingPathComponent("stdin.txt")
            try stdin.write(to: input, atomically: true, encoding: .utf8)
            switch language {
            case .python:
                guard let python = tools.python else { return .failure(.init(stage: "setup", message: "Python isn't installed. Run the file once (⌘R) and Kaimara offers to install it.")) }
                internalName = "main.py"
                executable = python
                arguments = ["-I", tracers.appendingPathComponent("pytrace.py").path]
            case .cpp, .c:
                guard let python = tools.lldbPython, let modules = tools.lldbModules else {
                    return .failure(.init(stage: "setup", message: "Tracing C and C++ uses LLDB, which comes with Apple's Command Line Tools:  xcode-select --install"))
                }
                internalName = language == .c ? "main.c" : "main.cpp"
                executable = python
                arguments = [tracers.appendingPathComponent("trace.py").path]
                environment["PYTHONPATH"] = modules
                environment["KAIMARA_TRACE_CC"] = language == .c ? "clang -std=c17" : "clang++ -std=c++17"
                environment["KAIMARA_TRACE_CWD"] = directory.path
            case .java:
                guard let jdk = tools.jdkBin else { return .failure(.init(stage: "setup", message: "Java isn't installed. Run the file once (⌘R) and Kaimara offers to install it.")) }
                guard let python = tools.lldbPython ?? tools.python else { return .failure(.init(stage: "setup", message: "Tracing Java needs Python 3 to start its tracer; none was found.")) }
                internalName = "Main.java"
                executable = python
                arguments = [tracers.appendingPathComponent("jtrace.py").path]
                environment["CODETRACE_JDK"] = jdk
                environment["KAIMARA_TRACE_BUILD"] = support.appendingPathComponent("java-tracer").path
            }
            let source = work.appendingPathComponent(internalName)
            try code.write(to: source, atomically: true, encoding: .utf8)
            arguments += [source.path, input.path, String(maxSteps)]
            if language == .python { arguments.append(directory.path) }

            let run = await Subprocess.run(executable, arguments, environment: environment,
                                           directory: language == .python ? directory : work, timeout: timeout)
            if language != .python { Subprocess.killStragglers(matching: work.appendingPathComponent("prog_traced").path) }
            if Task.isCancelled { return .failure(.init(stage: "cancelled", message: "")) }
            if run.timedOut {
                return .failure(.init(stage: "timeout", message: "Tracing took longer than \(Int(timeout)) seconds. Is the program waiting for input it wasn't given, or looping forever? Try a smaller input."))
            }
            return parse(run.output, stderr: run.errors, status: run.status, internalName: internalName, fileName: fileName, work: work)
        } catch {
            return .failure(.init(stage: "tracer", message: error.localizedDescription))
        }
    }

    static func parse(_ output: String, stderr: String, status: Int32, internalName: String, fileName: String, work: URL) -> Result<Trace, TraceFailure> {
        func named(_ s: String) -> String {
            s.replacingOccurrences(of: work.path + "/", with: "").replacingOccurrences(of: internalName, with: fileName)
        }
        guard let data = output.data(using: .utf8), !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let tail = String(stderr.suffix(3000)).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.init(stage: "tracer", message: tail.isEmpty ? "The tracer stopped without a result (exit \(status))." : named(tail)))
        }
        guard object["ok"] as? Bool == true, let steps = object["steps"] as? [[String: Any]], !steps.isEmpty else {
            return .failure(.init(stage: object["stage"] as? String ?? "tracer",
                                  message: named(object["error"] as? String ?? "The program produced no steps.")))
        }
        return .success(Trace(json: output,
                              steps: steps.map { TraceStep(line: $0["line"] as? Int ?? 0, crash: $0["crash"] as? Bool ?? false) },
                              truncated: object["truncated"] as? Bool ?? false))
    }
}

/// A child process with a time limit, read to the end without blocking a thread of the cooperative pool.
enum Subprocess {
    struct Outcome: Sendable { let status: Int32; let output: String; let errors: String; let timedOut: Bool }

    static func run(_ executable: String, _ arguments: [String], environment: [String: String], directory: URL, timeout: TimeInterval) async -> Outcome {
        let process = Process()
        let box = ProcessBox(process)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Outcome, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let out = Pipe(), err = Pipe()
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments
                    process.environment = environment
                    process.currentDirectoryURL = directory
                    process.standardOutput = out; process.standardError = err
                    process.standardInput = FileHandle.nullDevice
                    do { try process.run() } catch {
                        c.resume(returning: Outcome(status: 127, output: "", errors: error.localizedDescription, timedOut: false))
                        return
                    }
                    let timer = DispatchWorkItem { box.timedOut = true; box.kill() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                    // Both pipes are drained at once: a full stderr must not stall the child.
                    let group = DispatchGroup()
                    var errData = Data()
                    group.enter()
                    DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                    let outData = out.fileHandleForReading.readDataToEndOfFile()
                    group.wait()
                    process.waitUntilExit()
                    timer.cancel()
                    c.resume(returning: Outcome(status: process.terminationStatus, output: String(decoding: outData, as: UTF8.self),
                                                errors: String(decoding: errData, as: UTF8.self), timedOut: box.timedOut))
                }
            }
        } onCancel: { box.kill() }
    }

    /// The traced program is a grandchild (started by LLDB); make sure none outlives its trace.
    static func killStragglers(matching path: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill"); p.arguments = ["-9", "-f", path]
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
    }

    private final class ProcessBox: @unchecked Sendable {
        let process: Process
        private let lock = NSLock()
        private var _timedOut = false
        init(_ p: Process) { process = p }
        var timedOut: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _timedOut }
            set { lock.lock(); _timedOut = newValue; lock.unlock() }
        }
        func kill() { if process.isRunning { Foundation.kill(process.processIdentifier, SIGKILL) } }
    }
}
