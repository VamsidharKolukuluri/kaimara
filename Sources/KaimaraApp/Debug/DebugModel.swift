import Agent
import AppKit
import Combine
import Debugger
import EditorCore
import SwiftUI

/// Debugging in a workspace: breakpoints (kept per folder), building the
/// active file, and a `DebugSession` whose stops are shown in the editor.
@MainActor
final class DebugModel: ObservableObject {
    struct Location: Equatable { let url: URL; let line: Int }

    /// Trace records the whole run to walk through, back and forth; Live pauses a running program at breakpoints.
    enum Mode: String { case trace, live }
    @Published var mode: Mode = Mode(rawValue: UserDefaults.standard.string(forKey: "debug.mode") ?? "") ?? .trace {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "debug.mode"); syncMarks() }
    }

    let session = DebugSession()
    weak var ws: WorkspaceModel?
    @Published private(set) var breakpoints: [URL: Set<Int>] = [:]
    /// Breakpoints that stop only when an expression holds: its text, by file and line.
    @Published private(set) var conditions: [URL: [Int: String]] = [:]
    /// The breakpoint whose condition is being typed in the panel ("path:line").
    @Published var editingCondition: String?
    /// Expressions shown with their value at every stop.
    @Published var watches: [String] = [] {
        didSet {
            guard watches != oldValue else { return }
            session.watches = watches
            var all = UserDefaults.standard.dictionary(forKey: "debug.watches") as? [String: [String]] ?? [:]
            all[root.path] = watches.isEmpty ? nil : watches
            UserDefaults.standard.set(all, forKey: "debug.watches")
        }
    }
    /// Where the program is paused.
    @Published private(set) var location: Location?
    /// What is happening before the program runs ("Building…"), or why it could not.
    @Published private(set) var note: String?
    @Published private(set) var noteIsProblem = false
    @Published private(set) var preparing = false
    /// The file being debugged.
    private(set) var file: URL?
    private let root: URL
    private var startTask: Task<Void, Never>?
    private var stateSub: AnyCancellable?
    private var scopesSub: AnyCancellable?
    /// The running program's keyboard, when nothing was given in the Input box: what is typed in the panel goes here.
    private var keyboard: FileHandle?
    private var keyboardPath: String?
    @Published private(set) var acceptsInput = false

    init(root: URL) {
        self.root = root
        let saved = (UserDefaults.standard.dictionary(forKey: "debug.breakpoints") as? [String: [String: [Int]]])?[root.path] ?? [:]
        for (path, lines) in saved where FileManager.default.fileExists(atPath: path) {
            breakpoints[URL(fileURLWithPath: path).standardizedFileURL] = Set(lines)
        }
        let savedConditions = (UserDefaults.standard.dictionary(forKey: "debug.conditions") as? [String: [String: [String: String]]])?[root.path] ?? [:]
        for (path, byLine) in savedConditions {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let kept = Dictionary(uniqueKeysWithValues: byLine.compactMap { k, v in Int(k).map { ($0, v) } }).filter { breakpoints[url]?.contains($0.key) == true }
            if !kept.isEmpty { conditions[url] = kept }
        }
        watches = (UserDefaults.standard.dictionary(forKey: "debug.watches") as? [String: [String]])?[root.path] ?? []
        session.watches = watches
        session.onOutput = { [weak self] category, text in
            // LLDB narrating its own start-up is not the program's output.
            if category == "console", text.contains("launchCommands") || text.contains("(lldb) process launch")
                || (text.hasPrefix("Process ") && text.contains(" launched")) { return }
            self?.ws?.terminal.debugWrite(text, style: category == "stderr" ? "31" : category == "console" ? "2" : "")
        }
        session.onLocation = { [weak self] path, line in self?.arrived(path: path, line: line) }
        session.onEnd = { [weak self] code in self?.ended(code) }
        // @Published emits before the value changes: read it on the next turn of the run loop.
        stateSub = session.$state.receive(on: RunLoop.main).sink { [weak self] _ in self?.clearLocationIfRunning() }
        scopesSub = session.$scopes.receive(on: RunLoop.main).sink { [weak self] _ in self?.syncInlineValues() }
    }

    // MARK: What can be debugged

    enum Kind: Equatable {
        /// Built with debug information, then run under LLDB.
        case native(compiler: String)
        case python
    }

    static func kind(of url: URL) -> Kind? {
        switch url.pathExtension.lowercased() {
        case "c": .native(compiler: "cc -g -O0")
        case "cpp", "cc", "cxx", "c++", "cp": .native(compiler: "c++ -std=c++20 -g -O0")
        case "m": .native(compiler: "cc -g -O0 -framework Foundation")
        case "mm": .native(compiler: "c++ -std=c++20 -g -O0 -framework Foundation")
        case "swift": .native(compiler: "swiftc -g -Onone")
        case "rs": .native(compiler: "rustc -g")
        case "py", "pyw": .python
        default: nil
        }
    }

    var canDebugActive: Bool {
        guard let doc = ws?.activeDocument, doc.kind == .code else { return false }
        return Self.kind(of: doc.url) != nil
    }

    var isActive: Bool { preparing || session.isActive }

    // MARK: Breakpoints

    func toggleBreakpoint(_ url: URL, line: Int) {
        var lines = breakpoints[url] ?? []
        if lines.contains(line) {
            lines.remove(line)
            conditions[url]?[line] = nil
            if editingCondition == "\(url.path):\(line)" { editingCondition = nil }
        } else { lines.insert(line) }
        set(lines, for: url)
    }

    /// Makes the breakpoint at a line stop only when `text` holds (an expression in the program's language); empty text removes the condition.
    func setCondition(_ text: String, url: URL, line: Int) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var byLine = conditions[url] ?? [:]
        byLine[line] = t.isEmpty ? nil : t
        conditions[url] = byLine.isEmpty ? nil : byLine
        var lines = breakpoints[url] ?? []
        lines.insert(line)
        set(lines, for: url)
    }

    /// Opens the panel on a breakpoint's condition, adding the breakpoint if the line has none.
    func editCondition(_ url: URL, line: Int) {
        guard let ws else { return }
        if breakpoints[url]?.contains(line) != true { toggleBreakpoint(url, line: line) }
        mode = .live
        withAnimation(Motion.panel) { ws.rightPanel = .debug }
        editingCondition = "\(url.path):\(line)"
    }

    /// A file's breakpoints as the debugger takes them.
    private func points(for url: URL) -> [DebugBreakpoint] {
        (breakpoints[url] ?? []).sorted().map { DebugBreakpoint(line: $0, condition: conditions[url]?[$0]) }
    }

    /// Why the debugger could not place a breakpoint, when it said so.
    func unplacedReason(_ url: URL, line: Int) -> String? {
        session.isActive ? session.unplaced["\(realPath(url)):\(line)"] : nil
    }

    // MARK: Watches

    func addWatch(_ expression: String) {
        let e = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !e.isEmpty, !watches.contains(e) else { return }
        watches.append(e)
    }

    func removeWatch(_ expression: String) { watches.removeAll { $0 == expression } }

    func toggleBreakpointAtCaret() {
        guard let doc = ws?.activeDocument, let c = doc.controller else { return }
        toggleBreakpoint(doc.url.standardizedFileURL, line: c.lineIndex.lineNumber(at: c.textView.selectedRange().location))
    }

    func removeAllBreakpoints() {
        conditions = [:]
        editingCondition = nil
        for url in breakpoints.keys { set([], for: url) }
    }

    private func set(_ lines: Set<Int>, for url: URL) {
        breakpoints[url] = lines.isEmpty ? nil : lines
        persist()
        syncMarks()
        if session.isActive { session.setBreakpoints(points(for: url), path: realPath(url)) }
    }

    private func persist() {
        var all = UserDefaults.standard.dictionary(forKey: "debug.breakpoints") as? [String: [String: [Int]]] ?? [:]
        all[root.path] = Dictionary(uniqueKeysWithValues: breakpoints.map { ($0.key.path, $0.value.sorted()) })
        UserDefaults.standard.set(all, forKey: "debug.breakpoints")
        var kept = UserDefaults.standard.dictionary(forKey: "debug.conditions") as? [String: [String: [String: String]]] ?? [:]
        kept[root.path] = conditions.isEmpty ? nil : Dictionary(uniqueKeysWithValues: conditions.map { url, byLine in
            (url.path, Dictionary(uniqueKeysWithValues: byLine.map { (String($0.key), $0.value) }))
        })
        UserDefaults.standard.set(kept, forKey: "debug.conditions")
    }

    /// Gives every open editor its breakpoints and the paused line, and
    /// listens for clicks in its ruler. Called when an editor appears.
    func attach() { syncMarks() }

    func syncMarks() {
        guard let ws else { return }
        let tracing = mode == .trace && ws.rightPanel == .debug
        for (url, doc) in ws.documents {
            guard let c = doc.controller else { continue }
            c.breakpoints = breakpoints[url] ?? []
            c.conditionalBreakpoints = Set((conditions[url] ?? [:]).keys)
            c.onBreakpointMenu = { [weak self] line in self?.rulerMenu(url, line: line) }
            let traced = tracing && location == nil ? ws.trace.line(for: url) : nil
            c.debugLine = location?.url == url ? location?.line : traced
            c.debugLineIsError = traced != nil && ws.trace.isCrash
            c.lineRuns = traced != nil ? ws.trace.runsSoFar() : [:]
            c.onToggleBreakpoint = { [weak self] line in self?.rulerClicked(url, line: line) }
            c.onBreakpointsMoved = { [weak self] lines, moves in
                guard let self else { return }
                self.breakpoints[url] = lines.isEmpty ? nil : lines
                if let old = self.conditions[url] {
                    let moved = Dictionary(old.compactMap { line, text in moves[line].map { ($0, text) } }, uniquingKeysWith: { a, _ in a })
                    self.conditions[url] = moved.isEmpty ? nil : moved
                }
                self.editingCondition = nil
                self.persist()
            }
        }
        syncInlineValues()
    }

    /// While paused, the values of the variables each line mentions go beside the code.
    private func syncInlineValues() {
        guard let ws else { return }
        for (url, doc) in ws.documents {
            guard let c = doc.controller else { continue }
            guard session.isStopped, let location, location.url == url else { c.inlineValues = [:]; continue }
            let values = session.localValues
            c.inlineValues = values.isEmpty ? [:] : InlineValues.notes(
                lines: c.text.components(separatedBy: "\n"), pausedLine: location.line, values: values)
        }
    }

    /// A right-click beside a line.
    private func rulerMenu(_ url: URL, line: Int) -> NSMenu? {
        let menu = NSMenu()
        let has = breakpoints[url]?.contains(line) == true
        func item(_ title: String, _ action: @escaping () -> Void) {
            let i = NSMenuItem(title: title, action: #selector(MenuTarget.run(_:)), keyEquivalent: "")
            i.target = MenuTarget.shared
            i.representedObject = action
            menu.addItem(i)
        }
        item(has ? "Remove Breakpoint" : "Add Breakpoint") { [weak self] in self?.toggleBreakpoint(url, line: line) }
        item(conditions[url]?[line] == nil ? "Stop Here Only When…" : "Edit Condition…") { [weak self] in self?.editCondition(url, line: line) }
        if conditions[url]?[line] != nil {
            item("Remove Condition") { [weak self] in self?.setCondition("", url: url, line: line) }
        }
        return menu
    }

    /// A click beside a line: while a trace of the file is shown, it jumps to
    /// the step where that line runs next (⇧: previously); otherwise it sets a breakpoint.
    private func rulerClicked(_ url: URL, line: Int) {
        if let ws, mode == .trace, ws.rightPanel == .debug, ws.trace.file == url, ws.trace.phase == .loaded, !ws.trace.stale {
            ws.trace.jump(toLine: line, backwards: NSEvent.modifierFlags.contains(.shift))
        } else {
            toggleBreakpoint(url, line: line)
        }
    }

    // MARK: Starting

    /// F5: starts debugging the active file, or continues a paused program.
    func startOrContinue() {
        if session.isStopped { session.resume(); return }
        if isActive { return }
        start()
    }

    func start() {
        guard let ws, let doc = ws.activeDocument, doc.kind == .code, let kind = Self.kind(of: doc.url) else { NSSound.beep(); return }
        if doc.isDirty {
            do { try doc.save() } catch { NSAlert(error: error).runModal(); return }
            ws.scheduleStatus()
        }
        let url = doc.url.standardizedFileURL
        file = url
        note = nil; noteIsProblem = false
        preparing = true
        mode = .live
        withAnimation(Motion.panel) { ws.rightPanel = .debug }
        let tab = ws.terminal.beginDebugLog(title: url.lastPathComponent)
        tab.running = true
        ws.terminal.onStopDebug = { [weak self] in self?.stop() }
        startTask?.cancel()
        startTask = Task { [weak self] in
            guard let self else { return }
            let launch = await self.prepare(url, kind: kind)
            guard !Task.isCancelled else { return }
            guard let launch else { self.preparing = false; tab.running = false; return }
            self.note = nil
            // The real path: the debugger reports files that way, whatever link the folder was opened through.
            let points = Dictionary(self.breakpoints.keys.map { (realPath($0), self.points(for: $0)) }, uniquingKeysWith: { a, _ in a })
            await self.session.start(launch, breakpoints: points)
            self.preparing = false
            if let problem = self.session.problem { self.fail(problem) }
        }
    }

    private func fail(_ text: String) {
        closeKeyboard()
        note = text
        noteIsProblem = true
        ws?.terminal.debugWrite("\n" + text + "\n", style: "33")
        ws?.terminal.debugTab?.running = false
    }

    private func prepare(_ url: URL, kind: Kind) async -> DebugLaunch? {
        guard let ws else { return nil }
        let dir = url.deletingLastPathComponent()
        switch kind {
        case .native(let compiler):
            note = "Building…"
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-debug", isDirectory: true)
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let program = out.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            // Rust installed with rustup lives in ~/.cargo/bin, which a GUI app's PATH lacks.
            let command = "PATH=\"$HOME/.cargo/bin:$PATH\" \(compiler) \(RunRecipe.quote(realPath(url))) -o \(RunRecipe.quote(program.path))"
            let result = await ws.terminal.runForDebug(command, shown: "\(compiler) \(url.lastPathComponent)", directory: dir)
            guard !Task.isCancelled else { return nil }
            guard let result, result.status == 0 else {
                fail(result?.status == 127 ? "The compiler for this language isn't installed. Run the file once (⌘R) and Kaimara offers to install it." : "The build failed; the errors are in the Debug tab below.")
                return nil
            }
            guard let adapter = await Task.detached(operation: { DebugAdapters.lldb() }).value else {
                fail("LLDB isn't on this Mac. It comes with Apple's Command Line Tools:  xcode-select --install")
                return nil
            }
            var launch = DebugLaunch(engine: .lldb, adapter: adapter, program: program.path, directory: dir.path)
            launch.stdinPath = inputFile(for: url) ?? openKeyboard()
            return launch

        case .python:
            note = "Finding Python…"
            guard let python = await Self.findPython() else {
                fail("Python isn't installed. Run the file once (⌘R) and Kaimara offers to install it.")
                return nil
            }
            let support = WorkspaceModel.toolchains.appendingPathComponent("debugpy-\(python.version)")
            if !FileManager.default.fileExists(atPath: support.appendingPathComponent("debugpy").path) {
                note = "Getting Python's debugger (debugpy), once…"
                try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
                let install = "\(RunRecipe.quote(python.path)) -m pip install --quiet --disable-pip-version-check --target \(RunRecipe.quote(support.path)) debugpy"
                let result = await ws.terminal.runForDebug(install, shown: "pip install debugpy  (into Kaimara's own folder)", directory: dir)
                guard !Task.isCancelled else { return nil }
                guard let result, result.status == 0 else {
                    try? FileManager.default.removeItem(at: support)
                    fail("Python's debugger (debugpy) could not be downloaded; the reason is in the Debug tab below.")
                    return nil
                }
            }
            var launch = DebugLaunch(engine: .python(python: python.path), adapter: URL(fileURLWithPath: python.path),
                                     adapterArguments: ["-m", "debugpy.adapter"], adapterEnvironment: ["PYTHONPATH": support.path],
                                     program: realPath(url), directory: dir.path)
            if let input = inputFile(for: url) ?? openKeyboard() {
                // debugpy has no setting for standard input: a start-up module in the program's Python opens the file as stdin.
                let site = WorkspaceModel.toolchains.appendingPathComponent("debug-stdin")
                try? FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
                try? "import os, sys\n_p = os.environ.get(\"KAIMARA_STDIN\")\nif _p:\n    try:\n        sys.stdin = open(_p)\n    except OSError:\n        pass\n"
                    .write(to: site.appendingPathComponent("sitecustomize.py"), atomically: true, encoding: .utf8)
                launch.environment = ["KAIMARA_STDIN": input, "PYTHONPATH": site.path]
            }
            return launch
        }
    }

    /// The Input box's text for `url`, written to a file the program reads as its keyboard; nil when there is none.
    private func inputFile(for url: URL) -> String? {
        guard let text = ws?.trace.input(for: url), !text.isEmpty else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-debug", isDirectory: true).appendingPathComponent("stdin.txt")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return nil }
        return file.path
    }

    // MARK: Typing to the running program

    /// A pipe the program reads as its keyboard, held open here so lines can be typed while it runs.
    private func openKeyboard() -> String? {
        closeKeyboard()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-debug", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("keyboard-\(UUID().uuidString.prefix(8))").path
        guard mkfifo(path, 0o600) == 0 else { return nil }
        // Read-write: the program's open does not wait for a writer, and the pipe stays open between lines.
        let fd = open(path, O_RDWR | O_NONBLOCK)
        guard fd >= 0 else { unlink(path); return nil }
        keyboard = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        keyboardPath = path
        acceptsInput = true
        return path
    }

    /// Sends a line to the running program, as if typed at its keyboard.
    func sendInput(_ line: String) {
        guard let keyboard, session.isActive else { return }
        do {
            try keyboard.write(contentsOf: Data((line + "\n").utf8))
            ws?.terminal.debugWrite(line + "\n", style: "36")
        } catch { NSSound.beep() }
    }

    /// Tells the program there is no more input (what ⌃D does in a terminal).
    func endInput() {
        guard keyboard != nil else { return }
        try? keyboard?.close()
        keyboard = nil
        acceptsInput = false
    }

    private func closeKeyboard() {
        endInput()
        if let keyboardPath { unlink(keyboardPath) }
        keyboardPath = nil
    }

    /// The Python a terminal would use (the login shell's), else the one Kaimara installed.
    static func findPython() async -> (path: String, version: String)? {
        let tools = WorkspaceModel.toolchains.path
        let probe = "import sys; print('KAIMARA-PY|%s|%d.%d' % (sys.executable, sys.version_info[0], sys.version_info[1]))"
        let shell = ProcessInfo.processInfo.environment["SHELL"]
        // Apple's /usr/bin/python3 is a placeholder until the Command Line Tools are installed: do not wake its dialog.
        let user = "if command -v python3 >/dev/null 2>&1 && { [ \"$(command -v python3)\" != /usr/bin/python3 ] || xcode-select -p >/dev/null 2>&1; }; then python3 -c \(RunRecipe.quote(probe)); fi"
        let kaimara = "for p in \(RunRecipe.quote(tools))/data/installs/python/*/bin/python3; do [ -x \"$p\" ] && \"$p\" -c \(RunRecipe.quote(probe)) && break; done"
        for command in [RunRecipe.inLoginShell(user, shell: shell), kaimara] {
            let output = await Task.detached { () -> String in
                let p = Process(); let pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-c", command]
                p.standardOutput = pipe; p.standardError = Pipe(); p.standardInput = FileHandle.nullDevice
                guard (try? p.run()) != nil else { return "" }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return String(decoding: data, as: UTF8.self)
            }.value
            // The login shell may print other things (shell integration): find our line.
            for line in output.split(whereSeparator: \.isNewline) {
                guard let r = line.range(of: "KAIMARA-PY|") else { continue }
                let parts = line[r.upperBound...].split(separator: "|")
                if parts.count == 2 { return (String(parts[0]), String(parts[1])) }
            }
        }
        return nil
    }

    // MARK: Running

    func stop() {
        startTask?.cancel()
        startTask = nil
        preparing = false
        ws?.terminal.debugTab?.running = false
        closeKeyboard()
        Task { await session.stop() }
    }

    func restart() {
        Task {
            startTask?.cancel()
            await session.stop()
            if let file, ws?.activeDocument?.url.standardizedFileURL != file { ws?.open(file) }
            start()
        }
    }

    private func arrived(path: String, line: Int) {
        guard let ws else { return }
        // A stop inside a library whose source is not on this Mac: there is nothing to show, the stack still names it.
        guard FileManager.default.isReadableFile(atPath: path) else { location = nil; syncMarks(); return }
        // An open tab for this file, however its path is spelled; else open it.
        let real = realPath(URL(fileURLWithPath: path))
        let url = ws.documents.keys.first { realPath($0) == real } ?? URL(fileURLWithPath: path).standardizedFileURL
        location = Location(url: url, line: line)
        ws.open(url)
        syncMarks()
        Task {
            // A file opened just now gets its editor on the next layout pass.
            for _ in 0..<40 {
                if let c = ws.documents[url]?.controller, c.textView.window != nil {
                    guard self.location == Location(url: url, line: line) else { return }
                    self.syncMarks()
                    c.reveal(line: line)
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    private func ended(_ code: Int?) {
        location = nil
        closeKeyboard()
        syncMarks()
        guard let ws else { return }
        ws.terminal.debugTab?.running = false
        if session.problem == nil {
            ws.terminal.debugWrite("\n" + (code.map { $0 == 0 ? "✓ ended" : "✗ ended with exit \($0)" } ?? "ended") + "\n", style: code == 0 ? "32" : "2")
        }
    }

    /// The paused line follows `location`; a step that keeps running clears it.
    func clearLocationIfRunning() {
        if !session.isStopped, location != nil { location = nil; syncMarks() }
    }
}
