import Providers
import Agent
import AppKit
import SwiftTerm
import SwiftUI

/// One tab of the terminal panel: the user's shell, the agent's log of
/// commands it ran (with approval), or the output of Run; each streamed live.
@MainActor
final class TerminalTab: ObservableObject, Identifiable {
    enum Kind { case shell, agent, run, debug }
    let id = UUID()
    let kind: Kind
    @Published var title: String
    /// Agent and Run tabs: a command is running.
    @Published var running = false
    let view: TerminalView
    fileprivate var shellDelegate: ShellDelegate?
    fileprivate var agentDelegate: AgentTerminalDelegate?
    fileprivate var commandsRun = 0

    fileprivate init(kind: Kind, title: String, view: TerminalView) {
        self.kind = kind; self.title = title; self.view = view
    }

    /// The last lines on screen, for the agent's context.
    func recentText(maxLines: Int = 40) -> String {
        let data = view.getTerminal().getBufferAsData(kind: .normal)
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        while let l = lines.last, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.suffix(maxLines).joined(separator: "\n")
    }
}

/// The bottom terminal panel of a workspace: shells the user types into, and
/// one Agent tab where approved `run_command`s run in plain view.
@MainActor
final class TerminalModel: ObservableObject {
    let root: URL
    @Published var visible = false
    @Published var tabs: [TerminalTab] = []
    @Published var activeID: UUID?
    @Published var height: CGFloat = {
        let h = UserDefaults.standard.double(forKey: "terminal.height")
        return h > 0 ? CGFloat(h) : 220
    }() {
        didSet { UserDefaults.standard.set(Double(height), forKey: "terminal.height") }
    }
    private var paletteID: String?
    private var palette: Palette?

    init(root: URL) { self.root = root }

    var active: TerminalTab? { tabs.first { $0.id == activeID } }
    var agentTab: TerminalTab? { tabs.first { $0.kind == .agent } }

    // MARK: Showing

    /// ⌃`: show and focus; when already focused, hide and give focus back.
    func toggle(editor: NSView?) {
        if visible, isFocused {
            withAnimation(Motion.panel) { visible = false }
            if let editor { editor.window?.makeFirstResponder(editor) }
            return
        }
        if tabs.isEmpty { newShell() }
        if activeID == nil { activeID = tabs.first?.id }
        withAnimation(Motion.panel) { visible = true }
        focusSoon()
    }

    func hide(editor: NSView?) {
        let hadFocus = isFocused
        withAnimation(Motion.panel) { visible = false }
        if hadFocus, let editor { editor.window?.makeFirstResponder(editor) }
    }

    var isFocused: Bool {
        guard let v = active?.view, let r = v.window?.firstResponder as? NSView else { return false }
        return r === v || r.isDescendant(of: v)
    }

    func select(_ tab: TerminalTab, focus: Bool = true) {
        activeID = tab.id
        if focus { focusSoon() }
    }

    func focusSoon() {
        DispatchQueue.main.async { [weak self] in
            guard let v = self?.active?.view else { return }
            v.window?.makeFirstResponder(v)
        }
    }

    // MARK: Shells

    @discardableResult
    func newShell() -> TerminalTab {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "/bin/zsh"
        let name = (shell as NSString).lastPathComponent
        let tab = TerminalTab(kind: .shell, title: name, view: view)
        let d = ShellDelegate(); d.tab = tab; d.model = self
        tab.shellDelegate = d
        view.processDelegate = d
        style(view)
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"; env["COLORTERM"] = "truecolor"; env["TERM_PROGRAM"] = "Kaimara"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        env.merge(KaimaraProfile.cliEnvironment) { _, new in new }
        // A login shell ("-zsh"), as Terminal does, so PATH and profiles load.
        view.startProcess(executable: shell, args: [], environment: env.map { "\($0.key)=\($0.value)" },
                          execName: "-" + name, currentDirectory: root.path)
        tabs.append(tab)
        activeID = tab.id
        return tab
    }

    func close(_ tab: TerminalTab) {
        if tab.kind == .shell, let v = tab.view as? LocalProcessTerminalView { v.terminate() }
        if tab.kind == .agent { tab.agentDelegate?.process?.stop() }
        if tab.kind == .run { stopRun() }
        if tab.kind == .debug { onStopDebug?() }
        let i = tabs.firstIndex { $0.id == tab.id }
        tabs.removeAll { $0.id == tab.id }
        if activeID == tab.id { activeID = i.flatMap { tabs.indices.contains(max(0, $0 - 1)) ? tabs[max(0, $0 - 1)].id : nil } ?? tabs.first?.id }
        if tabs.isEmpty { withAnimation(Motion.panel) { visible = false } }
    }

    fileprivate func shellExited(_ tab: TerminalTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        close(tab)
    }

    /// Ends every shell (closing the folder).
    func shutdown() {
        for t in tabs { close(t) }
    }

    // MARK: Agent commands

    /// Runs an approved agent command in the Agent tab, showing the panel
    /// (without taking focus) so the user sees it happen and can type into it
    /// or stop it.
    func runForAgent(_ command: String, root: URL, timeout: TimeInterval) async throws -> CommandResult {
        try await execute(command, shown: command, in: agentTab ?? makeAgentTab(), root: root, timeout: timeout)
    }

    /// Runs `command` in a log tab (Agent or Run), printing `shown` as its
    /// heading and the exit status and time after it.
    private func execute(_ command: String, shown: String, in tab: TerminalTab, root: URL, timeout: TimeInterval, clear: Bool = false) async throws -> CommandResult {
        // Typing in a shell: follow to this tab (to answer a prompt). Otherwise focus stays put.
        let hadFocus = isFocused
        activeID = tab.id
        if hadFocus { focusSoon() }
        if !visible { withAnimation(Motion.panel) { visible = true } }
        let view = tab.view
        if clear { view.feed(text: "\u{1B}[2J\u{1B}[3J\u{1B}[H"); tab.commandsRun = 0 }
        let header = (tab.commandsRun > 0 ? "\r\n" : "") + "\u{1B}[2m❯\u{1B}[0m \u{1B}[1m\(shown.replacingOccurrences(of: "\n", with: "\r\n  "))\u{1B}[0m\r\n"
        view.feed(text: header + "\u{1B}[?25h")   // the cursor shows only while a command runs
        tab.commandsRun += 1
        tab.running = true
        defer { tab.running = false }
        let delegate = tab.agentDelegate
        let term = view.getTerminal()
        let start = Date()
        let result = try await PTYCommand.run(
            command, in: root, timeout: timeout, cols: term.cols, rows: term.rows,
            started: { p in DispatchQueue.main.async { delegate?.process = p } },
            output: { bytes in DispatchQueue.main.async { view.feed(byteArray: bytes[...]) } })
        let secs = Date().timeIntervalSince(start)
        let time = secs < 10 ? String(format: "%.1fs", secs) : "\(Int(secs.rounded()))s"
        let mark = result.status == 0 ? "\u{1B}[32m✓\u{1B}[0m" : "\u{1B}[31m✗ exit \(result.status)\u{1B}[0m"
        let note = result.timedOut ? " · timed out" : result.stopped ? " · stopped" : ""
        // After the output already queued on the main queue.
        DispatchQueue.main.async {
            delegate?.process = nil
            view.feed(text: "\u{1B}[?25l\r\n\(mark)\u{1B}[2m \(time)\(note)\u{1B}[0m\r\n")
        }
        return result
    }

    /// Stops the agent's running command (the tab's stop button).
    func stopAgentCommand() { agentTab?.agentDelegate?.process?.stop() }

    private func makeAgentTab() -> TerminalTab {
        let tab = makeLogTab(.agent, title: "Agent")
        tab.view.feed(text: "\u{1B}[?25l\u{1B}[2mCommands the agent runs appear here. You can type into a running command, or stop it.\u{1B}[0m\r\n\r\n")
        tabs.insert(tab, at: 0)
        return tab
    }

    /// A tab without a shell of its own: keystrokes go to its running command.
    private func makeLogTab(_ kind: TerminalTab.Kind, title: String) -> TerminalTab {
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        let tab = TerminalTab(kind: kind, title: title, view: view)
        let d = AgentTerminalDelegate()
        tab.agentDelegate = d
        view.terminalDelegate = d
        style(view)
        return tab
    }

    // MARK: Debug

    /// The Debug tab's stop button, and closing the tab.
    var onStopDebug: (() -> Void)?
    var debugTab: TerminalTab? { tabs.first { $0.kind == .debug } }

    /// Shows the Debug tab (the build, then the program's output), cleared for a new session.
    @discardableResult
    func beginDebugLog(title: String) -> TerminalTab {
        let tab = debugTab ?? {
            let t = makeLogTab(.debug, title: "Debug")
            tabs.append(t)
            return t
        }()
        tab.title = title
        tab.view.feed(text: "\u{1B}[2J\u{1B}[3J\u{1B}[H\u{1B}[?25l")
        tab.commandsRun = 0
        activeID = tab.id
        if !visible { withAnimation(Motion.panel) { visible = true } }
        return tab
    }

    /// A build step in the Debug tab, shown like a command.
    func runForDebug(_ command: String, shown: String? = nil, directory: URL) async -> CommandResult? {
        guard let tab = debugTab else { return nil }
        return try? await execute(command, shown: shown ?? command, in: tab, root: directory, timeout: 1_800)
    }

    /// Program output or a note from the debugger.
    func debugWrite(_ text: String, style: String = "") {
        guard let view = debugTab?.view else { return }
        let body = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        view.feed(text: style.isEmpty ? body : "\u{1B}[\(style)m\(body)\u{1B}[0m")
    }

    // MARK: Run

    /// The file whose program is running in the Run tab.
    @Published private(set) var runningFile: URL?
    private var runTask: Task<Void, Never>?
    var runTab: TerminalTab? { tabs.first { $0.kind == .run } }

    /// Runs a file's program in the Run tab (one tab, cleared for each run),
    /// in `directory`. A program still running there is stopped first. Focus
    /// stays in the editor; click the tab to type into the program.
    func run(_ command: String, shown: String, file: URL, directory: URL, then: (@MainActor (CommandResult?) -> Void)? = nil) {
        let previous = runTask
        previous?.cancel()
        runTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            let tab = self.runTab ?? {
                let t = self.makeLogTab(.run, title: "Run")
                t.view.feed(text: "\u{1B}[?25l")
                self.tabs.append(t)
                return t
            }()
            tab.title = file.lastPathComponent
            self.runningFile = file
            let result = try? await self.execute(command, shown: shown, in: tab, root: directory, timeout: 86_400, clear: true)
            self.runningFile = nil
            then?(result)
        }
    }

    /// Stops the program in the Run tab.
    func stopRun() { runTask?.cancel() }

    // MARK: Theme

    func apply(_ p: Palette) {
        guard paletteID != p.theme.id || palette == nil else { return }
        paletteID = p.theme.id
        palette = p
        for t in tabs { style(t.view) }
    }

    private func style(_ v: TerminalView) {
        v.font = NSFont.monospacedSystemFont(ofSize: max(10, EditorController.fontSize - 1), weight: .regular)
        v.optionAsMetaKey = false   // keep ⌥ for typing accented characters
        guard let p = palette ?? Optional(ThemeStore.shared.palette) else { return }
        v.nativeBackgroundColor = p.background
        v.nativeForegroundColor = p.text
        v.caretColor = p.caret
        v.selectedTextBackgroundColor = p.selection
        v.installColors(TerminalColors.ansi(p))
        // SwiftTerm draws a legacy scroller with a grey track; use the quiet overlay style.
        for case let s as NSScroller in v.subviews {
            s.scrollerStyle = .overlay
            s.knobStyle = p.theme.appearance == .dark ? .light : .dark
        }
        v.needsDisplay = true
    }
}

/// The CommandRunner the app gives the agent: commands run in the panel.
struct TerminalCommandRunner: CommandRunner {
    let terminal: TerminalModel
    func run(_ command: String, in root: URL, timeout: TimeInterval) async throws -> CommandResult {
        try await terminal.runForAgent(command, root: root, timeout: timeout)
    }
}

// MARK: Delegates

private final class ShellDelegate: LocalProcessTerminalViewDelegate {
    weak var tab: TerminalTab?
    weak var model: TerminalModel?
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let t = TerminalTitle.short(title)
        MainActor.assumeIsolated { if let t { tab?.title = t } }
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let tab = self.tab else { return }
            self.model?.shellExited(tab)
        }
    }
}

/// The Agent tab has no shell of its own: keystrokes go to the command
/// that is running, if any.
private final class AgentTerminalDelegate: TerminalViewDelegate {
    var process: PTYProcess? {
        didSet { if let process, cols > 0 { process.resize(cols: cols, rows: rows) } }
    }
    private var cols = 0, rows = 0
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        cols = newCols; rows = newRows
        process?.resize(cols: newCols, rows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let process, process.isRunning { process.write(Array(data)) } else { NSSound.beep() }
    }
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let s = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

/// Shells set titles like "user@host: ~/src/app"; a tab only needs "app".
enum TerminalTitle {
    static func short(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespaces)
        if let colon = t.lastIndex(of: ":"), t[..<colon].contains("@") {
            t = String(t[t.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        } else if t.contains("@") {
            return nil
        }
        if t.contains("/") { t = (t as NSString).lastPathComponent }
        if t == "~" || t.isEmpty { return t.isEmpty ? nil : "~" }
        return String(t.prefix(28))
    }
}

// MARK: Colours

/// The 16 ANSI colours drawn from the theme, so `ls` and test output use the
/// theme's own soft hues instead of xterm's saturated defaults.
enum TerminalColors {
    static func ansi(_ p: Palette) -> [SwiftTerm.Color] {
        let dark = luminance(p.background) < 0.5
        var candidates = p.lanes + [p.diffAdded, p.diffRemoved, p.accent]
        for k in ["keyword", "string", "number", "type", "function", "constant"] { candidates.append(p.syntaxColor(k)) }
        let hues: [CGFloat] = [0, 120, 50, 220, 300, 185]   // red green yellow blue magenta cyan
        let base = hues.map { pick(hue: $0, from: candidates, dark: dark) }
        let black = dark ? mix(p.background, p.text, 0.28) : mix(p.text, p.background, 0.1)
        let white = dark ? mix(p.text, p.background, 0.12) : mix(p.background, p.text, 0.3)
        let brightBlack = p.secondaryText
        let brightWhite = dark ? p.text : mix(p.background, p.text, 0.15)
        let bright = base.map { dark ? mix($0, .white, 0.18) : mix($0, .black, 0.12) }
        return ([black] + base + [white, brightBlack] + bright + [brightWhite]).map(term)
    }

    private static func pick(hue target: CGFloat, from colors: [NSColor], dark: Bool) -> NSColor {
        var best: (NSColor, CGFloat)?
        for c in colors {
            guard let s = c.usingColorSpace(.sRGB), s.saturationComponent > 0.18 else { continue }
            let h = s.hueComponent * 360
            let d = min(abs(h - target), 360 - abs(h - target))
            if d < (best?.1 ?? 32) { best = (s, d) }
        }
        if let best { return best.0 }
        return NSColor(hue: target / 360, saturation: dark ? 0.45 : 0.6, brightness: dark ? 0.85 : 0.6, alpha: 1)
    }

    private static func mix(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        let a = a.usingColorSpace(.sRGB) ?? a, b = b.usingColorSpace(.sRGB) ?? b
        return NSColor(srgbRed: a.redComponent + (b.redComponent - a.redComponent) * t,
                       green: a.greenComponent + (b.greenComponent - a.greenComponent) * t,
                       blue: a.blueComponent + (b.blueComponent - a.blueComponent) * t, alpha: 1)
    }

    private static func luminance(_ c: NSColor) -> CGFloat {
        let s = c.usingColorSpace(.sRGB) ?? c
        return 0.2126 * s.redComponent + 0.7152 * s.greenComponent + 0.0722 * s.blueComponent
    }

    private static func term(_ c: NSColor) -> SwiftTerm.Color {
        let s = c.usingColorSpace(.sRGB) ?? c
        func v(_ x: CGFloat) -> UInt16 { UInt16(max(0, min(1, x)) * 65535) }
        return SwiftTerm.Color(red: v(s.redComponent), green: v(s.greenComponent), blue: v(s.blueComponent))
    }
}
