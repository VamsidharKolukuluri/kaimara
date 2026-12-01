import Combine
import Foundation

/// How to start a program under a debugger.
public struct DebugLaunch: Sendable, Equatable {
    public enum Engine: Sendable, Equatable {
        /// LLDB (C, C++, Objective-C, Swift, Rust, Zig): `program` is the built executable.
        case lldb
        /// debugpy: `program` is the script; `python` runs it.
        case python(python: String)
    }
    public var engine: Engine
    /// The adapter's executable, its arguments and extra environment.
    public var adapter: URL
    public var adapterArguments: [String]
    public var adapterEnvironment: [String: String]
    public var program: String
    public var arguments: [String]
    public var directory: String
    /// A file the program reads as its standard input.
    public var stdinPath: String?
    /// Extra environment for the program itself (Python).
    public var environment: [String: String] = [:]

    public init(engine: Engine, adapter: URL, adapterArguments: [String] = [], adapterEnvironment: [String: String] = [:],
                program: String, arguments: [String] = [], directory: String) {
        self.engine = engine; self.adapter = adapter; self.adapterArguments = adapterArguments
        self.adapterEnvironment = adapterEnvironment; self.program = program; self.arguments = arguments; self.directory = directory
    }

    var launchArguments: JSON {
        let args = JSON.array(arguments.map(JSON.string))
        switch engine {
        case .lldb:
            var launch: [String: JSON] = ["program": .string(program), "args": args, "cwd": .string(directory), "stopOnEntry": false]
            if let stdinPath {
                // This lldb-dap has no setting for standard input, so the launch is spelled out as an LLDB command.
                func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
                let tail = arguments.isEmpty ? "" : " -- " + arguments.map(q).joined(separator: " ")
                launch["launchCommands"] = [.string("process launch -s -w \(q(directory)) -i \(q(stdinPath))\(tail)")]
            }
            return .object(launch)
        case .python(let python):
            var launch: [String: JSON] = ["program": .string(program), "args": args, "cwd": .string(directory), "console": "internalConsole",
                                          "justMyCode": true, "python": [.string(python)], "stopOnEntry": false, "redirectOutput": true]
            if !environment.isEmpty { launch["env"] = .object(environment.mapValues(JSON.string)) }
            return .object(launch)
        }
    }
}

/// A place to stop: a line, and optionally a condition that must hold for the stop to happen.
public struct DebugBreakpoint: Sendable, Equatable, ExpressibleByIntegerLiteral {
    public var line: Int
    public var condition: String?
    public init(line: Int, condition: String? = nil) {
        self.line = line
        let c = condition?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.condition = c?.isEmpty == false ? c : nil
    }
    public init(integerLiteral value: Int) { self.init(line: value) }
}

/// A watched expression's value at the current stop.
public struct WatchValue: Sendable, Equatable {
    public let value: String
    /// The expression could not be evaluated here; `value` says why.
    public let failed: Bool
    /// Differs from its value at the previous stop.
    public let changed: Bool
}

public struct DebugFrame: Identifiable, Sendable, Equatable {
    public let id: Int
    public let name: String
    /// The source file, when the frame has one on disk.
    public let path: String?
    public let line: Int
}

/// A variable (or a scope, at the top level). Its children are fetched when
/// it is opened.
@MainActor
public final class DebugVariable: ObservableObject, Identifiable {
    public let id = UUID()
    public let name: String
    public let value: String
    public let type: String?
    /// Nonzero when the variable has children to fetch.
    public let reference: Int
    /// Its value differs from the last time the program stopped.
    public let changed: Bool
    @Published public var children: [DebugVariable]?
    @Published public var isExpanded = false
    /// Where it sits in the tree ("Locals/point/x"), to carry open rows and changes from stop to stop.
    public let path: String

    init(name: String, value: String, type: String?, reference: Int, changed: Bool, path: String) {
        self.name = name; self.value = value; self.type = type; self.reference = reference; self.changed = changed; self.path = path
    }
}

/// One run of a program under a debug adapter: start it, set breakpoints,
/// step, and read the stack and variables whenever it stops.
@MainActor
public final class DebugSession: ObservableObject {
    public enum State: Equatable {
        case idle, starting, running
        /// Stopped, with the adapter's reason ("breakpoint", "step", "exception"…).
        case stopped(String)
        case ended
    }

    @Published public private(set) var state: State = .idle
    @Published public private(set) var frames: [DebugFrame] = []
    @Published public private(set) var selectedFrame: Int?
    /// The scopes of the selected frame, each with its variables.
    @Published public private(set) var scopes: [DebugVariable] = []
    /// What went wrong starting or running, in a sentence.
    @Published public private(set) var problem: String?
    /// Detail for a stop on an exception or signal.
    @Published public private(set) var stopDetail: String?

    /// Program output and debugger notes: (category, text). Categories are
    /// the protocol's: "stdout", "stderr", "console".
    public var onOutput: ((String, String) -> Void)?
    /// The selected frame changed: show this file and line.
    public var onLocation: ((String, Int) -> Void)?
    public var onEnd: ((Int?) -> Void)?

    /// Expressions evaluated at every stop, in the selected frame.
    public var watches: [String] = [] { didSet { if watches != oldValue { refreshWatches() } } }
    @Published public private(set) var watchValues: [String: WatchValue] = [:]
    /// Lines whose breakpoint the debugger could not place ("path:line" → why), as it reported.
    @Published public private(set) var unplaced: [String: String] = [:]

    private var client: DAPClient?
    private var threadID = 1
    private var breakpoints: [String: [DebugBreakpoint]] = [:]
    private var previousWatches: [String: String] = [:]
    private var configured = false
    private var exitCode: Int?
    /// Values at the previous stop, by tree path, to mark what changed.
    private var previousValues: [String: String] = [:]
    private var currentValues: [String: String] = [:]
    private var expandedPaths: Set<String> = []
    private var generation = 0

    public init() {}

    public var isActive: Bool { state == .starting || state == .running || isStopped }
    public var isStopped: Bool { if case .stopped = state { return true }; return false }

    // MARK: Starting and stopping

    public func start(_ launch: DebugLaunch, breakpoints: [String: [DebugBreakpoint]]) async {
        await stop()
        generation += 1
        let gen = generation
        self.breakpoints = breakpoints
        state = .starting
        problem = nil; stopDetail = nil; exitCode = nil; configured = false
        frames = []; scopes = []; selectedFrame = nil; previousValues = [:]; currentValues = [:]; expandedPaths = []
        watchValues = [:]; previousWatches = [:]; unplaced = [:]

        var env = ProcessInfo.processInfo.environment
        env.merge(launch.adapterEnvironment) { _, new in new }
        let client = DAPClient(executable: launch.adapter, arguments: launch.adapterArguments, environment: env,
                               directory: URL(fileURLWithPath: launch.directory))
        self.client = client
        let (initialized, initializedSignal) = AsyncStream<Void>.makeStream()
        client.onEvent = { [weak self] name, body in
            if name == "initialized" { initializedSignal.yield(); initializedSignal.finish() }
            Task { @MainActor in self?.handle(event: name, body: body, generation: gen) }
        }
        client.onRequest = { _, _ in nil }   // runInTerminal and the like: not offered
        client.onClose = { [weak self] stderr in
            initializedSignal.finish()
            Task { @MainActor in self?.adapterClosed(stderr, generation: gen) }
        }
        do {
            try client.start()
            _ = try await client.request("initialize", [
                "clientID": "kaimara", "clientName": "Kaimara", "adapterID": "kaimara", "pathFormat": "path",
                "linesStartAt1": true, "columnsStartAt1": true, "supportsVariableType": true,
                "supportsRunInTerminalRequest": false,
            ])
            // The launch response may come only after configuration is done, so it is awaited last.
            let launchArguments = launch.launchArguments
            let launched = Task { () throws -> JSON in
                do { return try await client.request("launch", launchArguments) }
                catch { initializedSignal.finish(); throw error }   // a refused launch never gets "initialized"
            }
            var ready = false
            for await _ in initialized { ready = true; break }
            guard ready else {
                _ = try await launched.value
                throw DAPError("The debugger did not start the program.")
            }
            guard generation == gen, self.client === client else { return }
            for (path, lines) in self.breakpoints { try await send(breakpoints: lines, path: path) }
            _ = try? await client.request("setExceptionBreakpoints", ["filters": .array(Self.exceptionFilters(launch.engine))])
            _ = try await client.request("configurationDone")
            configured = true
            _ = try await launched.value
            if generation == gen, state == .starting { state = .running }
        } catch {
            guard generation == gen else { return }
            fail(error.localizedDescription)
        }
    }

    private static func exceptionFilters(_ engine: DebugLaunch.Engine) -> [JSON] {
        switch engine {
        case .lldb: return []
        case .python: return ["uncaught"]
        }
    }

    public func stop() async {
        guard let client else { return }
        self.client = nil
        generation += 1
        if state != .ended, state != .idle {
            // Ask politely, but do not wait on an adapter that is stuck.
            let ask = Task { _ = try? await client.request("disconnect", ["terminateDebuggee": true]) }
            let limit = Task { try? await Task.sleep(for: .milliseconds(700)); client.stop() }
            await ask.value
            limit.cancel()
        }
        client.stop()
        finish()
    }

    private func fail(_ message: String) {
        if problem == nil { problem = message }
        client?.stop()
        client = nil
        finish()
    }

    private func finish() {
        let wasActive = state != .idle && state != .ended
        frames = []; scopes = []; selectedFrame = nil; stopDetail = nil; watchValues = [:]
        state = .ended
        if wasActive { onEnd?(exitCode) }
    }

    private func adapterClosed(_ stderr: String, generation gen: Int) {
        guard gen == generation, client != nil else { return }
        client = nil
        if state == .starting {
            problem = stderr.isEmpty ? "The debugger could not start." : String(stderr.suffix(600))
        }
        finish()
    }

    /// Requests from the user go to the adapter one after another, in the
    /// order they were made: a breakpoint set just before Continue is in place first.
    private var tail: Task<Void, Never>?
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = tail
        tail = Task { await previous?.value; await work() }
    }

    // MARK: Breakpoints

    /// Sets the breakpoints of one file (replacing what it had); takes effect at once in a running session.
    public func setBreakpoints(_ lines: [DebugBreakpoint], path: String) {
        breakpoints[path] = lines
        guard configured, client != nil else { return }
        enqueue { [weak self] in try? await self?.send(breakpoints: lines, path: path) }
    }

    private func send(breakpoints points: [DebugBreakpoint], path: String) async throws {
        guard let client else { return }
        let reply = try await client.request("setBreakpoints", [
            "source": ["path": .string(path), "name": .string((path as NSString).lastPathComponent)],
            "breakpoints": .array(points.map { b in
                var o: [String: JSON] = ["line": .number(Double(b.line))]
                if let c = b.condition { o["condition"] = .string(c) }
                return .object(o)
            }),
            "lines": .array(points.map { .number(Double($0.line)) }),
            "sourceModified": false,
        ])
        // What the debugger could not place (a line with no code, a condition it cannot read).
        var missing = unplaced.filter { !$0.key.hasPrefix(path + ":") }
        for (b, answer) in zip(points, reply["breakpoints"].array) where answer["verified"].bool == false {
            if let why = answer["message"].string, !why.isEmpty { missing["\(path):\(b.line)"] = why }
        }
        if missing != unplaced { unplaced = missing }
    }

    // MARK: Stepping

    public func resume() { step("continue") }
    public func stepOver() { step("next") }
    public func stepInto() { step("stepIn") }
    public func stepOut() { step("stepOut") }

    public func pause() {
        guard state == .running, let client else { return }
        let id = threadID
        enqueue { _ = try? await client.request("pause", ["threadId": .number(Double(id))]) }
    }

    private func step(_ command: String) {
        guard isStopped, let client else { return }
        let id = threadID
        state = .running
        stopDetail = nil
        enqueue { _ = try? await client.request(command, ["threadId": .number(Double(id))]) }
    }

    // MARK: Events

    private func handle(event: String, body: JSON, generation gen: Int) {
        guard gen == generation else { return }
        switch event {
        case "output":
            let category = body["category"].string ?? "console"
            if category != "telemetry", let text = body["output"].string { onOutput?(category, text) }
        case "stopped":
            if let id = body["threadId"].int { threadID = id }
            let reason = body["reason"].string ?? "pause"
            stopDetail = reason == "exception" || reason == "signal" ? (body["text"].string ?? body["description"].string) : nil
            Task { await stopped(reason: reason, generation: gen) }
        case "continued":
            if isStopped { state = .running }
        case "exited":
            exitCode = body["exitCode"].int
        case "terminated":
            client?.stop()
            client = nil
            finish()
        default: break
        }
    }

    private func stopped(reason: String, generation gen: Int) async {
        guard let client else { return }
        let reply = try? await client.request("stackTrace", ["threadId": .number(Double(threadID)), "startFrame": 0, "levels": 64])
        guard gen == generation, self.client === client else { return }
        frames = (reply?["stackFrames"].array ?? []).compactMap { f in
            guard let id = f["id"].int else { return nil }
            return DebugFrame(id: id, name: f["name"].string ?? "?", path: f["source"]["path"].string, line: f["line"].int ?? 0)
        }
        previousValues = currentValues
        currentValues = [:]
        previousWatches = watchValues.filter { !$0.value.failed }.mapValues(\.value)
        state = .stopped(reason)
        // The innermost frame with source on disk: a stop inside a library shows the caller's line.
        let frame = frames.first { $0.path.map { FileManager.default.fileExists(atPath: $0) } ?? false } ?? frames.first
        if let frame { await select(frame: frame.id) }
    }

    /// Shows a frame of the stack: its place in the source and its variables.
    public func select(frame id: Int) async {
        guard let client, let frame = frames.first(where: { $0.id == id }) else { return }
        selectedFrame = id
        if let path = frame.path, frame.line > 0 { onLocation?(path, frame.line) }
        let gen = generation
        let reply = try? await client.request("scopes", ["frameId": .number(Double(id))])
        guard gen == generation, selectedFrame == id else { return }
        var result: [DebugVariable] = []
        for (i, s) in (reply?["scopes"].array ?? []).enumerated() {
            let name = s["name"].string ?? "Scope"
            let scope = DebugVariable(name: name, value: "", type: nil, reference: s["variablesReference"].int ?? 0,
                                      changed: false, path: name)
            // The first scope (locals) opens by itself; registers and globals wait to be asked.
            if i == 0 || expandedPaths.contains(scope.path), s["expensive"].bool != true || expandedPaths.contains(scope.path) {
                await load(scope)
                scope.isExpanded = true
            }
            result.append(scope)
        }
        guard gen == generation, selectedFrame == id else { return }
        scopes = result
        await evaluateWatches()
    }

    // MARK: Watches

    private func refreshWatches() {
        guard isStopped else { return }
        enqueue { [weak self] in await self?.evaluateWatches() }
    }

    private func evaluateWatches() async {
        guard let client, isStopped else { return }
        let gen = generation, frame = selectedFrame
        var values: [String: WatchValue] = [:]
        for expression in watches {
            var args: [String: JSON] = ["expression": .string(expression), "context": "watch"]
            if let frame { args["frameId"] = .number(Double(frame)) }
            do {
                let result = try await client.request("evaluate", .object(args))["result"].string ?? ""
                let before = previousWatches[expression]
                values[expression] = WatchValue(value: result, failed: false, changed: before != nil && before != result)
            } catch {
                values[expression] = WatchValue(value: "not available here", failed: true, changed: false)
            }
            guard gen == generation, selectedFrame == frame else { return }
        }
        watchValues = values
    }

    /// The selected frame's variables by name, for showing beside the code:
    /// plain values only, the debugger's own groupings left out.
    public var localValues: [String: String] {
        var out: [String: String] = [:]
        for scope in scopes.prefix(1) {
            for v in scope.children ?? [] where !v.name.contains(" ") && !v.value.isEmpty { out[v.name] = v.value }
        }
        return out
    }

    /// Opens or closes a variable, fetching its children the first time.
    public func toggle(_ variable: DebugVariable) async {
        if variable.isExpanded {
            variable.isExpanded = false
            expandedPaths.remove(variable.path)
            return
        }
        expandedPaths.insert(variable.path)
        if variable.children == nil { await load(variable) }
        variable.isExpanded = true
    }

    private func load(_ parent: DebugVariable) async {
        guard let client, parent.reference != 0 else { parent.children = []; return }
        let reply = try? await client.request("variables", ["variablesReference": .number(Double(parent.reference))])
        var children: [DebugVariable] = []
        for v in (reply?["variables"].array ?? []).prefix(500) {
            let name = v["name"].string ?? "?"
            let value = v["value"].string ?? ""
            let path = parent.path + "/" + name
            currentValues[path] = value
            let before = previousValues[path]
            let child = DebugVariable(name: name, value: value, type: v["type"].string, reference: v["variablesReference"].int ?? 0,
                                      changed: before != nil && before != value, path: path)
            children.append(child)
        }
        parent.children = children
        // Rows the user had open stay open from one stop to the next.
        for child in children where child.reference != 0 && expandedPaths.contains(child.path) {
            await load(child)
            child.isExpanded = true
        }
    }

    /// Evaluates an expression in the selected frame (for the console line).
    public func evaluate(_ expression: String) async -> String {
        guard let client, isStopped else { return "The program is not paused." }
        var args: [String: JSON] = ["expression": .string(expression), "context": "repl"]
        if let selectedFrame { args["frameId"] = .number(Double(selectedFrame)) }
        do { return try await client.request("evaluate", .object(args))["result"].string ?? "" }
        catch { return error.localizedDescription }
    }
}
