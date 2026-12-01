import Debugger
import SwiftUI
import Tracing

/// The debugger: controls, where the program is paused, its call stack and
/// variables (values that changed since the last stop are marked), and the
/// breakpoints of the folder.
struct DebugPanel: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var debug: DebugModel
    @ObservedObject var session: DebugSession
    @ObservedObject var trace: TraceModel
    @EnvironmentObject var theme: ThemeStore
    @State private var expression = ""
    @State private var evaluation: String?
    @State private var showInput = false
    @State private var newWatch = ""
    @State private var typed = ""
    @State private var addingWatch = false

    /// The active file's program input (shared with Trace).
    private var liveInput: Binding<String> {
        let url = ws.activeDocument?.url.standardizedFileURL
        return Binding(get: { url.map { trace.input(for: $0) } ?? "" }, set: { text in if let url { trace.setInput(text, for: url) } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: "Debug") {
                QuietSegments(options: [
                    .init(DebugModel.Mode.trace, title: "Trace", help: "Record the whole run, then walk through it forwards and backwards"),
                    .init(.live, title: "Live", help: "Run the program and pause it at breakpoints"),
                ], selection: $debug.mode)
            }
            switch debug.mode {
            case .trace: TracePanel(ws: ws, trace: trace)
            case .live: live
            }
        }
        .onChange(of: session.state) { _, _ in evaluation = nil }
    }

    private var live: some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 0) {
            controls.padding(.horizontal, 12).padding(.bottom, 8)
            status.padding(.horizontal, 16).padding(.bottom, 10)
            if debug.acceptsInput && session.isActive {
                HStack(spacing: 8) {
                    QuietField(prompt: "Type what the program reads, then Return", symbol: "keyboard", text: $typed, clearable: false) {
                        debug.sendInput(typed)
                        typed = ""
                    }
                    Button("End") { debug.endInput() }.buttonStyle(.plain)
                        .font(.system(size: 11)).foregroundStyle(p.dim)
                        .help("Tell the program there is no more input  (what ⌃D does in a terminal)")
                }
                .padding(.leading, 12).padding(.trailing, 16).padding(.bottom, 10)
                .transition(.opacity)
            }
            if showInput || !liveInput.wrappedValue.isEmpty {
                ProgramInputBox(text: liveInput, readsWith: ws.activeDocument.flatMap { TraceLanguage.of($0.url)?.inputName })
                    .padding(.horizontal, 12).padding(.bottom, 10)
            }
            Rectangle().fill(p.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if session.isStopped {
                        heading("Call Stack")
                        ForEach(session.frames) { frame in
                            FrameRow(frame: frame, selected: frame.id == session.selectedFrame) {
                                Task { await session.select(frame: frame.id) }
                            }
                        }
                        ForEach(session.scopes) { scope in
                            VariableRow(variable: scope, depth: 0, isScope: true, session: session)
                        }
                    }
                    if session.isStopped || !debug.watches.isEmpty {
                        heading("Watch", action: addingWatch ? nil : ("Add", { addingWatch = true }))
                        ForEach(debug.watches, id: \.self) { expression in
                            WatchRow(expression: expression, value: session.isStopped ? session.watchValues[expression] : nil) { debug.removeWatch(expression) }
                        }
                        if addingWatch {
                            QuietField(prompt: "An expression to keep an eye on", symbol: "eye", text: $newWatch) {
                                debug.addWatch(newWatch)
                                newWatch = ""; addingWatch = false
                            }
                            .padding(.horizontal, 4).padding(.vertical, 3)
                        } else if debug.watches.isEmpty {
                            Text("Expressions shown with their value every time the program pauses.")
                                .font(.system(size: 11.5)).foregroundStyle(p.dim)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                        }
                    }
                    heading("Breakpoints", action: debug.breakpoints.isEmpty ? nil : ("Remove All", { debug.removeAllBreakpoints() }))
                    if debug.breakpoints.isEmpty {
                        Text("Click beside a line number to stop the program there.")
                            .font(.system(size: 11.5)).foregroundStyle(p.dim)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                    }
                    ForEach(breakpointList, id: \.id) { b in
                        BreakpointRow(name: ws.relativePath(b.url), line: b.line,
                                      condition: debug.conditions[b.url]?[b.line],
                                      problem: debug.unplacedReason(b.url, line: b.line),
                                      editing: Binding(get: { debug.editingCondition == b.id }, set: { debug.editingCondition = $0 ? b.id : nil }),
                                      setCondition: { debug.setCondition($0, url: b.url, line: b.line) },
                                      open: { ws.open(b.url); DispatchQueue.main.async { ws.documents[b.url]?.controller?.goTo(line: b.line) } },
                                      remove: { debug.toggleBreakpoint(b.url, line: b.line) })
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 12)
            }
            if session.isStopped {
                Rectangle().fill(p.hairline).frame(height: 1)
                VStack(alignment: .leading, spacing: 6) {
                    QuietField(prompt: "Evaluate an expression", symbol: "equal", text: $expression) {
                        let e = expression.trimmingCharacters(in: .whitespaces)
                        guard !e.isEmpty else { return }
                        Task { evaluation = await session.evaluate(e) }
                    }
                    if let evaluation {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(evaluation).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(p.fg)
                                .lineLimit(6).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            let e = expression.trimmingCharacters(in: .whitespaces)
                            if !e.isEmpty, !debug.watches.contains(e) {
                                Button("Watch") { debug.addWatch(e) }.buttonStyle(.plain)
                                    .font(.system(size: 11)).foregroundStyle(p.tint)
                                    .help("Keep showing this expression's value at every pause")
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
    }

    private var breakpointList: [(id: String, url: URL, line: Int)] {
        debug.breakpoints.sorted { $0.key.path < $1.key.path }.flatMap { url, lines in
            lines.sorted().map { (id: "\(url.path):\($0)", url: url, line: $0) }
        }
    }

    // MARK: Controls

    private var controls: some View {
        let stopped = session.isStopped
        let active = debug.isActive
        return HStack(spacing: 2) {
            if session.state == .running {
                DebugControl(symbol: "pause.fill", help: "Pause", enabled: true) { session.pause() }
            } else {
                DebugControl(symbol: "play.fill", help: stopped ? "Continue  F5" : "Start Debugging  F5",
                             enabled: stopped || (!active && debug.canDebugActive), prominent: true) { debug.startOrContinue() }
            }
            DebugControl(symbol: "arrow.right.to.line", help: "Step Over  F10", enabled: stopped) { session.stepOver() }
            DebugControl(symbol: "arrow.down.to.line", help: "Step Into  F11", enabled: stopped) { session.stepInto() }
            DebugControl(symbol: "arrow.up.to.line", help: "Step Out  ⇧F11", enabled: stopped) { session.stepOut() }
            Spacer()
            QuietToggleChip(title: "Input", symbol: "keyboard", isOn: Binding(get: { showInput || !liveInput.wrappedValue.isEmpty }, set: { showInput = $0; if !$0 { liveInput.wrappedValue = "" } }))
                .help("What the program reads from the keyboard, prepared before it starts. Leave it empty to type while it runs.")
            DebugControl(symbol: "arrow.clockwise", help: "Restart", enabled: active) { debug.restart() }
            DebugControl(symbol: "stop.fill", help: "Stop  ⇧F5", enabled: active) { debug.stop() }
        }
    }

    // MARK: Status

    private var status: some View {
        let p = theme.palette
        let (text, problem): (String, Bool) = {
            if let note = debug.note { return (note, debug.noteIsProblem) }
            switch session.state {
            case .starting: return ("Starting…", false)
            case .running: return ("Running", false)
            case .stopped(let reason):
                let place = debug.location.map { " · \($0.url.lastPathComponent):\($0.line)" } ?? ""
                let why: String = switch reason {
                case "breakpoint": "Paused at a breakpoint"
                case "step": "Paused after a step"
                case "exception", "signal": "Stopped on an error"
                case "entry": "Paused at the start"
                default: "Paused"
                }
                return (why + place + (session.stopDetail.map { "\n" + $0 } ?? ""), reason == "exception" || reason == "signal")
            case .idle, .ended:
                if debug.preparing { return ("Starting…", false) }
                return (debug.canDebugActive
                        ? "Set a breakpoint beside a line number, then press Start."
                        : "Open a C, C++, Objective-C, Swift, Rust or Python file to debug it.", false)
            }
        }()
        return Text(text).font(.system(size: 11.5))
            .foregroundStyle(problem ? Color(nsColor: p.lane(4)) : p.dim)
            .lineLimit(5).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ title: String, action: (String, () -> Void)? = nil) -> some View {
        HStack {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.palette.dim)
            Spacer()
            if let action {
                Button(action.0, action: action.1).buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(theme.palette.tint)
            }
        }
        .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 4)
    }
}

struct DebugControl: View {
    let symbol: String
    let help: String
    let enabled: Bool
    var prominent = false
    let action: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(prominent && enabled ? p.tint : (hover && enabled ? p.fg : p.dim))
                .frame(width: 30, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(p.fg.opacity(hover && enabled ? 0.07 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .onHover { hover = $0 }
        .animation(Motion.quick, value: hover)
        .animation(Motion.quick, value: enabled)
        .help(help)
    }
}

private struct FrameRow: View {
    let frame: DebugFrame
    let selected: Bool
    let select: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 6) {
            Text(frame.name).font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(selected ? p.tint : p.fg.opacity(frame.path == nil ? 0.5 : 0.9)).lineLimit(1)
            Spacer(minLength: 4)
            if let path = frame.path {
                Text(verbatim: "\((path as NSString).lastPathComponent):\(frame.line)").font(.system(size: 10.5)).foregroundStyle(p.dim).lineLimit(1)
            }
        }
        .padding(.horizontal, 8).frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(selected ? 0.075 : (hover ? 0.04 : 0))))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hover = $0 }
    }
}

/// A scope or a variable; one with parts opens to show them.
private struct VariableRow: View {
    @ObservedObject var variable: DebugVariable
    let depth: Int
    var isScope = false
    let session: DebugSession
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Image(systemName: variable.reference != 0 ? "chevron.right" : "")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(variable.isExpanded ? 90 : 0))
                    .frame(width: 10).foregroundStyle(p.dim)
                if isScope {
                    Text(variable.name).font(.system(size: 11, weight: .semibold)).foregroundStyle(p.dim)
                } else {
                    Text(variable.name).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(p.dim).lineLimit(1)
                        .layoutPriority(1)
                    Text(variable.value).font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(variable.changed ? p.tint : p.fg.opacity(0.92))
                        .lineLimit(1).truncationMode(.tail)
                    if variable.changed {
                        Circle().fill(p.tint).frame(width: 4, height: 4).help("Changed since the last stop")
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(depth) * 12 + (isScope ? 0 : 2)).padding(.trailing, 6)
            .frame(height: isScope ? 26 : 21, alignment: isScope ? .bottom : .center)
            .padding(.bottom, isScope ? 3 : 0)
            .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(hover && !isScope ? 0.04 : 0)))
            .contentShape(Rectangle())
            .onTapGesture { if variable.reference != 0 { Task { await session.toggle(variable) } } }
            .onHover { hover = $0 }
            .help(isScope ? "" : [variable.type, variable.value].compactMap { $0 }.joined(separator: "\n"))
            .contextMenu {
                if !isScope {
                    Button("Copy Value") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(variable.value, forType: .string)
                    }
                }
            }
            if variable.isExpanded {
                ForEach(variable.children ?? []) { child in
                    VariableRow(variable: child, depth: isScope ? 0 : depth + 1, session: session)
                }
            }
        }
        .animation(Motion.quick, value: variable.isExpanded)
    }
}

/// A breakpoint: where it is, the condition it waits for (click to change), and a way to remove it.
private struct BreakpointRow: View {
    let name: String
    let line: Int
    let condition: String?
    /// Why the debugger could not place it, when it said so.
    let problem: String?
    @Binding var editing: Bool
    let setCondition: (String) -> Void
    let open: () -> Void
    let remove: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false
    @State private var draft = ""

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Circle().fill(Color(nsColor: p.lane(4))).opacity(problem == nil ? 1 : 0.4).frame(width: 7, height: 7)
                Text(name).font(.system(size: 11.5)).foregroundStyle(p.fg.opacity(0.9)).lineLimit(1).truncationMode(.head)
                Text("\(line)").font(.system(size: 11)).foregroundStyle(p.dim)
                Spacer(minLength: 4)
                if condition == nil && !editing {
                    Button("when…") { editing = true }.buttonStyle(.plain)
                        .font(.system(size: 10.5)).foregroundStyle(p.dim)
                        .opacity(hover ? 1 : 0).help("Stop here only when an expression holds")
                }
                Button(action: remove) {
                    Image(systemName: "xmark").font(.system(size: 7.5, weight: .bold)).foregroundStyle(p.dim).frame(width: 16, height: 16)
                }
                .buttonStyle(.plain).opacity(hover ? 1 : 0).help("Remove this breakpoint")
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
            if editing {
                QuietField(prompt: "Stop only when…  e.g.  i == 7", symbol: "equal", text: $draft) {
                    setCondition(draft)
                    editing = false
                }
                .padding(.leading, 14).padding(.bottom, 4)
                .onAppear { draft = condition ?? "" }
                .onExitCommand { editing = false }
            } else if let condition {
                HStack(spacing: 5) {
                    Text("when").font(.system(size: 10.5)).foregroundStyle(p.dim)
                    Text(condition).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.fg.opacity(0.8)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 14).frame(height: 18).padding(.bottom, 2)
                .contentShape(Rectangle())
                .onTapGesture { editing = true }
                .help("Click to change the condition")
            }
            if let problem {
                Text(problem).font(.system(size: 10.5)).foregroundStyle(p.dim).lineLimit(2)
                    .padding(.leading, 14).padding(.bottom, 3)
            }
        }
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(hover ? 0.04 : 0)))
        .onHover { hover = $0 }
        .animation(Motion.quick, value: editing)
        .animation(Motion.quick, value: hover)
    }
}

/// A watched expression and its value at this pause.
private struct WatchRow: View {
    let expression: String
    let value: WatchValue?
    let remove: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 6) {
            Text(expression).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(p.dim).lineLimit(1).layoutPriority(1)
            if let value {
                Text(value.value).font(.system(size: 11.5, design: value.failed ? .default : .monospaced))
                    .foregroundStyle(value.failed ? p.dim.opacity(0.7) : (value.changed ? p.tint : p.fg.opacity(0.92)))
                    .lineLimit(1).truncationMode(.tail)
                if value.changed {
                    Circle().fill(p.tint).frame(width: 4, height: 4).help("Changed since the last stop")
                }
            }
            Spacer(minLength: 4)
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 7.5, weight: .bold)).foregroundStyle(p.dim).frame(width: 16, height: 16)
            }
            .buttonStyle(.plain).opacity(hover ? 1 : 0).help("Stop watching this")
        }
        .padding(.leading, 17).padding(.trailing, 8).frame(height: 21)
        .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(hover ? 0.04 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .help(value.map { "\(expression)\n\($0.value)" } ?? expression)
    }
}

/// What the program reads from the keyboard, typed before it runs.
struct ProgramInputBox: View {
    @Binding var text: String
    let readsWith: String?
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 4) {
            Text("Input: what the program reads with \(readsWith ?? "its input")")
                .font(.system(size: 11)).foregroundStyle(p.dim).padding(.leading, 4)
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .foregroundStyle(p.fg)
                .padding(.horizontal, 6).padding(.vertical, 5)
                .frame(height: 58)
                .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.045)))
        }
    }
}
