import AppKit
import Combine
import EditorCore
import SwiftUI
import Tracing
import WebKit

/// Trace: the whole run of the active file recorded step by step, then
/// walked forwards and backwards. The editor marks the line of the step;
/// the Debug panel draws the stack and the heap at that step.
@MainActor
final class TraceModel: ObservableObject {
    enum Phase: Equatable {
        case empty
        case tracing
        case loaded
        case failed(TraceFailure)
    }

    weak var ws: WorkspaceModel?
    @Published private(set) var phase: Phase = .empty
    @Published private(set) var trace: Trace?
    /// The file the trace is of.
    @Published private(set) var file: URL?
    @Published private(set) var step = 0
    /// The file was edited after it was traced: lines may have moved.
    @Published private(set) var stale = false
    /// A newer trace is being made while the last one stays on screen.
    @Published private(set) var refreshing = false
    @Published var playing = false { didSet { if playing != oldValue { playing ? startPlaying() : playTimer?.invalidate() } } }
    /// Re-trace a moment after typing stops, staying on the same step.
    @Published var live: Bool = UserDefaults.standard.object(forKey: "trace.live") as? Bool ?? true {
        didSet { UserDefaults.standard.set(live, forKey: "trace.live") }
    }
    /// What each file's program reads from standard input.
    @Published private var inputs: [URL: String] = [:]

    /// The input of the file in front (the Input box edits this).
    var input: String {
        get { activeURL.map { inputs[$0] ?? "" } ?? "" }
        set {
            guard let url = activeURL, inputs[url] ?? "" != newValue else { return }
            inputs[url] = newValue.isEmpty ? nil : newValue
            if url == file { scheduleLive() }
        }
    }
    private var activeURL: URL? { ws?.activeDocument?.url.standardizedFileURL }

    /// The input given for `url` (the Live debugger feeds the program the same text).
    func input(for url: URL) -> String { inputs[url] ?? "" }
    func setInput(_ text: String, for url: URL) { inputs[url] = text.isEmpty ? nil : text }

    /// The diagram's web view, made the first time a trace is shown (not at launch).
    private(set) lazy var web: TraceWeb = {
        let w = TraceWeb()
        w.onStep = { [weak self] by in self?.go(to: (self?.step ?? 0) + by) }
        return w
    }()
    private var task: Task<Void, Never>?
    private var liveTimer: Timer?
    private var playTimer: Timer?
    private var tools: TraceTools?


    // MARK: What can be traced

    var activeLanguage: TraceLanguage? {
        guard let doc = ws?.activeDocument, doc.kind == .code else { return nil }
        return TraceLanguage.of(doc.url)
    }

    var count: Int { trace?.steps.count ?? 0 }
    var currentLine: Int? { phase == .loaded && !stale ? trace?.steps[safe: step]?.line : nil }
    var isCrash: Bool { trace?.steps[safe: step]?.crash ?? false }

    /// The line marked in `url`'s editor, if the trace is of that file.
    func line(for url: URL) -> Int? { url == file ? currentLine : nil }

    // MARK: Tracing

    /// Traces the active file from its current text (saved or not).
    func start(keepingStep: Bool = false) {
        guard let ws, let doc = ws.activeDocument, doc.kind == .code, let language = TraceLanguage.of(doc.url), let code = doc.text else { NSSound.beep(); return }
        let url = doc.url.standardizedFileURL
        if url != file {
            file = url
            trace = nil
            step = 0
        }
        liveTimer?.invalidate()
        playing = false
        let keep = keepingStep && trace != nil
        if keep { refreshing = true } else { phase = .tracing; web.showEmpty("") }
        let stdin = inputs[url] ?? ""
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            let tools = await self.findTools(for: language)
            guard !Task.isCancelled else { return }
            let result = await Tracer.trace(code: code, fileName: url.lastPathComponent, language: language, stdin: stdin,
                                            directory: url.deletingLastPathComponent(),
                                            support: WorkspaceModel.toolchains.appendingPathComponent("trace"), tools: tools)
            guard !Task.isCancelled else { return }
            self.refreshing = false
            switch result {
            case .success(let trace):
                self.trace = trace
                self.step = keep ? min(self.step, trace.steps.count - 1) : 0
                self.stale = false
                self.phase = .loaded
                self.web.load(trace, step: self.step)
            case .failure(let failure):
                if failure.stage == "setup" { self.tools = nil }   // look again next time: it may have been installed since
                // While typing, a half-written line fails to compile: keep the last good trace on screen.
                if keep, failure.stage == "compile" { self.compileNote = failure.message } else {
                    self.trace = nil
                    self.phase = .failed(failure)
                    self.web.showEmpty("")
                }
            }
            if case .success = result { self.compileNote = nil }
            ws.debug.syncMarks()
            self.revealStep()
        }
    }

    /// The compile error of the latest live re-trace (the last good trace stays shown).
    @Published private(set) var compileNote: String?

    func clear() {
        task?.cancel()
        liveTimer?.invalidate()
        playing = false
        let hadTrace = trace != nil
        trace = nil; file = nil; phase = .empty; stale = false; refreshing = false; compileNote = nil
        if hadTrace { web.showEmpty("") }
        ws?.debug.syncMarks()
    }

    private func findTools(for language: TraceLanguage) async -> TraceTools {
        var t = tools ?? TraceTools()
        if t.lldbPython == nil, language != .python {
            if let l = await Task.detached(operation: { TraceTools.lldb() }).value { t.lldbPython = l.python; t.lldbModules = l.modules }
        }
        if t.python == nil, language == .python || (language == .java && t.lldbPython == nil) {
            t.python = await DebugModel.findPython()?.path
        }
        if t.jdkBin == nil, language == .java { t.jdkBin = await Self.findJDK() }
        tools = t
        return t
    }

    /// A JDK's `bin`: the one a terminal would use, Homebrew's (which is not on the PATH), or Kaimara's own.
    private static func findJDK() async -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"]
        let tools = WorkspaceModel.toolchains.path
        let probe = "if javac -version >/dev/null 2>&1; then echo \"KAIMARA-JDK|$(dirname \"$(command -v javac)\")\"; fi"
        let fallbacks = "for d in /opt/homebrew/opt/openjdk/bin /usr/local/opt/openjdk/bin \(RunRecipe.quote(tools))/data/installs/java/*/bin; do if [ -x \"$d/javac\" ]; then echo \"KAIMARA-JDK|$d\"; break; fi; done"
        for command in [RunRecipe.inLoginShell(probe, shell: shell), fallbacks] {
            let output = await Task.detached { () -> String in
                let p = Process(); let pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = ["-c", command]
                p.standardOutput = pipe; p.standardError = Pipe(); p.standardInput = FileHandle.nullDevice
                guard (try? p.run()) != nil else { return "" }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return String(decoding: data, as: UTF8.self)
            }.value
            for line in output.split(whereSeparator: \.isNewline) {
                if let r = line.range(of: "KAIMARA-JDK|") { return String(line[r.upperBound...]) }
            }
        }
        return nil
    }

    // MARK: Editing

    /// The traced file's text changed.
    func edited(_ controller: EditorController) {
        guard let file, phase == .loaded || phase == .tracing || compileNote != nil,
              ws?.documents[file]?.controller === controller else { return }
        if !stale { stale = true; ws?.debug.syncMarks() }
        playing = false
        scheduleLive()
    }

    private func scheduleLive() {
        liveTimer?.invalidate()
        guard live, let ws, ws.rightPanel == .debug, ws.debug.mode == .trace, trace != nil || compileNote != nil,
              ws.activeDocument?.url.standardizedFileURL == file else { return }
        liveTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.start(keepingStep: true) }
        }
    }

    // MARK: Stepping

    func go(to n: Int, reveal: Bool = true) {
        guard phase == .loaded, count > 0 else { return }
        let target = max(0, min(count - 1, n))
        guard target != step else { if target == count - 1 { playing = false }; return }
        step = target
        web.go(step)
        ws?.debug.syncMarks()
        if reveal { revealStep() }
        if step == count - 1 { playing = false }
    }

    func next() { go(to: step + 1) }
    func previous() { go(to: step - 1) }

    /// The next step (or with `backwards`, the previous one) in which `line` runs, wrapping round.
    func jump(toLine line: Int, backwards: Bool = false) {
        guard let steps = trace?.steps, !steps.isEmpty, !stale else { return }
        let n = steps.count
        for k in 1...n {
            let j = backwards ? (step - k + n * 2) % n : (step + k) % n
            if steps[j].line == line { go(to: j, reveal: false); return }
        }
        NSSound.beep()   // this line never runs
    }

    /// How many times each line has run up to the step shown (for the ruler).
    func runsSoFar() -> [Int: Int] {
        guard let steps = trace?.steps, !stale else { return [:] }
        var counts: [Int: Int] = [:]
        for s in steps.prefix(step + 1) { counts[s.line, default: 0] += 1 }
        return counts
    }

    private func revealStep() {
        guard let ws, let file, let line = currentLine, let c = ws.documents[file]?.controller,
              ws.activeDocument?.url.standardizedFileURL == file else { return }
        c.scrollToShow(line: line)
    }

    private func startPlaying() {
        playTimer?.invalidate()
        guard phase == .loaded else { playing = false; return }
        if step >= count - 1 { go(to: 0) }
        playTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playing else { return }
                self.next()
            }
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// The web view that draws a trace: the Code Trace diagram, themed from the editor's palette.
@MainActor
final class TraceWeb: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let view: WKWebView
    /// Arrow keys and Space pressed in the diagram.
    var onStep: ((Int) -> Void)?
    /// A script error in the page (the scripted checks read it).
    private(set) var lastError: String?
    private(set) var ready = false
    private var pending: [() -> Void] = []
    private var themeID: String?

    override init() {
        // The handler must be in the configuration before the view copies it.
        let relay = WeakHandler()
        let config = WKWebViewConfiguration()
        config.userContentController.add(relay, name: "kaimara")
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        relay.target = self
        view.navigationDelegate = self
        view.setValue(false, forKey: "drawsBackground")   // the panel's own colour shows through
        view.allowsMagnification = false
        view.pageZoom = 0.86   // the page's sizes were chosen for a browser tab; the panel is denser
        view.loadHTMLString(Tracer.viewerHTML(), baseURL: nil)
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "ready":
                ready = true
                let work = pending; pending = []
                work.forEach { $0() }
            case "step": if let by = body["by"] as? Int { onStep?(by) }
            case "error": lastError = body["message"] as? String
            default: break
            }
        }
    }

    /// Links in a note never navigate the panel away.
    nonisolated func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        await MainActor.run { action.navigationType == .other ? .allow : .cancel }
    }

    private func whenReady(_ work: @escaping () -> Void) { if ready { work() } else { pending.append(work) } }

    func load(_ trace: Trace, step: Int) {
        whenReady { [view] in
            view.callAsyncJavaScript("return kaimaraLoad(trace, step)", arguments: ["trace": trace.json, "step": step], in: nil, in: .page) { _ in }
        }
    }

    func go(_ step: Int) { whenReady { [view] in view.evaluateJavaScript("kaimaraGo(\(step))") } }

    func showEmpty(_ text: String) {
        whenReady { [view] in view.callAsyncJavaScript("kaimaraEmpty(text)", arguments: ["text": text], in: nil, in: .page) { _ in } }
    }

    func apply(_ p: Palette) {
        guard themeID != p.theme.id else { return }
        themeID = p.theme.id
        let dark = p.theme.appearance == .dark
        func css(_ c: NSColor, _ alpha: CGFloat = 1) -> String {
            let s = c.usingColorSpace(.sRGB) ?? c
            return "rgba(\(Int(round(s.redComponent * 255))),\(Int(round(s.greenComponent * 255))),\(Int(round(s.blueComponent * 255))),\(alpha * s.alphaComponent))"
        }
        let vars: [String: String] = [
            "--bg": "transparent", "--panel": css(p.background), "--ink": css(p.text), "--muted": css(p.secondaryText),
            "--line": css(p.separator), "--accent": css(p.accent), "--accent-soft": css(p.accent, 0.16),
            "--arrow": css(p.accent), "--good": css(p.lane(3)), "--good-soft": css(p.lane(3), 0.16),
            "--bad": css(p.lane(4)), "--bad-soft": css(p.lane(4), 0.16),
            "--frame": css(p.text, dark ? 0.06 : 0.045), "--heap": css(p.accent, dark ? 0.09 : 0.07),
        ]
        whenReady { [view] in
            view.callAsyncJavaScript("kaimaraTheme(vars, dark)", arguments: ["vars": vars, "dark": dark], in: nil, in: .page) { _ in }
        }
    }

    /// Runs a script in the page and gives its result (the scripted checks look at what is drawn).
    func evaluate(_ script: String) async -> Any? {
        await withCheckedContinuation { c in
            view.evaluateJavaScript(script) { value, _ in c.resume(returning: value) }
        }
    }
}

/// WKUserContentController keeps its handlers alive; this keeps it from keeping the model.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: (NSObject & WKScriptMessageHandler)?
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(c, didReceive: message)
    }
}

struct TraceWebHost: NSViewRepresentable {
    let web: TraceWeb
    let palette: Palette
    func makeNSView(context: Context) -> WKWebView { web.apply(palette); return web.view }
    func updateNSView(_ view: WKWebView, context: Context) { web.apply(palette) }
}
