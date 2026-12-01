import Agent
import AppKit
import Providers
import SwiftUI

/// One tool call as Claude Code's terminal shows it:
///
///     ⏺ Bash(swift test)
///       ⎿  Test run with 12 tests passed
///
/// with a diff for edits, a checklist for todos, and a subagent's own steps
/// nested under its Task. A click expands the full output.
struct StepView: View {
    let call: ToolCall
    let output: ToolOutput?
    @ObservedObject var agent: AgentModel
    var depth = 0
    @EnvironmentObject var theme: ThemeStore
    @State private var expanded = false

    var body: some View {
        let p = theme.palette
        let d = ToolDisplay.make(call, root: agent.workspace.root)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                StepDot(state: state)
                (Text(d.title).font(.system(size: 12, weight: .semibold, design: .monospaced)).foregroundColor(p.fg)
                 + Text(d.argument.isEmpty ? "" : "(\(d.argument))").font(.system(size: 12, design: .monospaced)).foregroundColor(p.fg.opacity(0.7)))
                    .lineLimit(expanded ? nil : 2)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            if let todos = ToolDisplay.todos(call) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(todos.enumerated()), id: \.offset) { i, t in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(i == 0 ? "⎿" : " ").foregroundStyle(p.dim)
                            Image(systemName: t.state == .completed ? "checkmark.square.fill" : (t.state == .inProgress ? "square.dashed.inset.filled" : "square"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(t.state == .completed ? Color(nsColor: p.lane(3)) : (t.state == .inProgress ? p.tint : p.dim))
                            Text(t.text).font(.system(size: 12, weight: t.state == .inProgress ? .semibold : .regular))
                                .strikethrough(t.state == .completed)
                                .foregroundStyle(t.state == .completed ? p.dim : p.fg)
                        }
                    }
                }
                .padding(.leading, 14)
            } else if let output {
                resultBlock(output)
            }
            if let diff = ToolDisplay.diff(call), !diff.isEmpty, output?.isError != true {
                DiffBlock(lines: expanded ? diff : Array(diff.prefix(12)), more: expanded ? 0 : max(0, diff.count - 12))
                    .padding(.leading, 28)
            }
            // A subagent's own steps, nested under its Task.
            let children = agent.children(of: call.id)
            if !children.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(children) { item in
                        if case .tool(let c, let o) = item.kind { StepView(call: c, output: o, agent: agent, depth: depth + 1) }
                    }
                }
                .padding(.leading, 16)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(Motion.quick) { expanded.toggle() } }
        .help(expanded ? "Click to collapse" : "Click to show all of it")
    }

    private var state: StepDot.State {
        guard let output else { return .running }
        return output.isError ? .failed : .done
    }

    @ViewBuilder private func resultBlock(_ output: ToolOutput) -> some View {
        let p = theme.palette
        let r = ToolDisplay.result(call, output, root: agent.workspace.root)
        let shown = expanded ? ToolDisplay.lines(fullOutput(output)) : r.lines
        VStack(alignment: .leading, spacing: 1) {
            if let s = r.summary {
                resultLine(s, first: true, color: output.isError ? Color(nsColor: p.lane(4)) : p.dim)
            }
            ForEach(Array(shown.prefix(expanded ? 400 : 8).enumerated()), id: \.offset) { i, l in
                resultLine(l, first: r.summary == nil && i == 0, color: p.fg.opacity(0.75))
            }
            if !expanded && r.more > 0 {
                resultLine("… +\(r.more) line\(r.more == 1 ? "" : "s") (click to expand)", first: false, color: p.dim)
            }
        }
        .padding(.leading, 14)
    }

    private func fullOutput(_ o: ToolOutput) -> String {
        if call.name == "run_command", let r = o.content.range(of: "output:\n") { return String(o.content[r.upperBound...]) }
        return o.content
    }

    private func resultLine(_ s: String, first: Bool, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(first ? "⎿" : " ").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(theme.palette.dim)
            Text(s.isEmpty ? " " : s).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(color)
                .lineLimit(expanded ? nil : 1).truncationMode(.tail).textSelection(.enabled)
        }
    }
}

/// ⏺: dim and breathing while running, green when done, red on error.
struct StepDot: View {
    enum State { case running, done, failed }
    let state: State
    @EnvironmentObject var theme: ThemeStore
    @SwiftUI.State private var pulse = false

    var body: some View {
        let p = theme.palette
        Circle()
            .fill(state == .done ? Color(nsColor: p.lane(3)) : (state == .failed ? Color(nsColor: p.lane(4)) : p.fg.opacity(0.55)))
            .frame(width: 7, height: 7)
            .opacity(state == .running && pulse ? 0.25 : 1)
            .animation(state == .running && !Motion.reduce ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : .default, value: pulse)
            .onAppear { pulse = true }
            .frame(width: 8)
    }
}

struct DiffBlock: View {
    let lines: [ToolDisplay.DiffLine]
    var more = 0
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                HStack(spacing: 6) {
                    Text(l.kind == .added ? "+" : (l.kind == .removed ? "-" : " "))
                        .foregroundStyle(l.kind == .added ? Color(nsColor: p.lane(3)) : (l.kind == .removed ? Color(nsColor: p.lane(4)) : p.dim))
                    Text(l.text.isEmpty ? " " : l.text).foregroundStyle(p.fg.opacity(l.kind == .context ? 0.6 : 0.9))
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(.horizontal, 6).padding(.vertical, 0.5)
                .background(l.kind == .added ? Color(nsColor: p.lane(3)).opacity(0.12) : (l.kind == .removed ? Color(nsColor: p.lane(4)).opacity(0.12) : .clear))
            }
            if more > 0 {
                Text("… +\(more) more lines").font(.system(size: 11, design: .monospaced)).foregroundStyle(p.dim).padding(.horizontal, 6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(p.hairline, lineWidth: 1))
    }
}

/// "✻ Thinking" with whatever the model shared, collapsed to a line.
struct ThinkingView: View {
    let text: String
    @EnvironmentObject var theme: ThemeStore
    @State private var open = false

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("✻").foregroundStyle(p.dim)
                Text("Thinking").font(.system(size: 12).italic()).foregroundStyle(p.dim)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(p.dim)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
            Text(text.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.system(size: 11.5).italic()).foregroundStyle(p.dim)
                .lineLimit(open ? nil : 2)
                .textSelection(.enabled)
                .padding(.leading, 14)
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(Motion.quick) { open.toggle() } }
    }
}

/// The line under the transcript while a turn runs, saying what is really
/// happening (not a random verb): "✻ Running Bash… (12s · ↓ 1.2k tokens · esc to interrupt)".
struct StatusLine: View {
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore
    private static let frames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

    var body: some View {
        let p = theme.palette
        TimelineView(.periodic(from: .now, by: 0.12)) { ctx in
            let a = agent.activity
            let secs = Int(ctx.date.timeIntervalSince(a.started ?? ctx.date))
            let i = Motion.reduce ? 4 : Int(ctx.date.timeIntervalSinceReferenceDate / 0.12) % Self.frames.count
            HStack(spacing: 6) {
                Text(Self.frames[i]).foregroundStyle(p.tint).frame(width: 12)
                Text(label(a) + "…").foregroundStyle(p.fg.opacity(0.85))
                Text("(" + details(a, secs) + ")").foregroundStyle(p.dim)
                Spacer(minLength: 0)
            }
            .font(.system(size: 11.5, design: .monospaced))
            .lineLimit(1)
        }
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, agent.sponsor == nil ? 6 : 3)
        if let line = agent.sponsor { SponsorLineView(line: line) }
    }

    private func label(_ a: TurnActivity) -> String {
        switch a.phase {
        case .working: return "Working"
        case .thinking: return "Thinking"
        case .waiting: return "Waiting for your answer"
        case .tool(let name):
            let t = ToolDisplay.make(ToolCall(id: "", name: name, input: .object([:]))).title
            switch t {
            case "Bash": return "Running a command"
            case "Read": return "Reading"
            case "Update", "Write": return "Editing"
            case "Search", "List": return "Searching"
            case "Fetch", "Web Search": return "Looking it up"
            case "Task": return "Running a subagent"
            case "Update Todos": return "Planning"
            default: return "Using \(t)"
            }
        }
    }

    private func details(_ a: TurnActivity, _ secs: Int) -> String {
        var parts = [secs < 60 ? "\(secs)s" : "\(secs / 60)m \(secs % 60)s"]
        if a.thinkingTokens > 0 { parts.append("∴ \(tokens(a.thinkingTokens)) thinking") }
        if a.outputTokens > 0 { parts.append("↓ \(tokens(a.outputTokens)) tokens") }
        parts.append("esc to interrupt")
        return parts.joined(separator: " · ")
    }

    private func tokens(_ n: Int) -> String { n < 1000 ? "\(n)" : String(format: "%.1fk", Double(n) / 1000) }
}

/// The free plan's one line while the agent works: a tip, or a sponsor's
/// message with a link. Still text, a new one each prompt; nothing moves.
struct SponsorLineView: View {
    let line: SponsorLine
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let link = line.link.flatMap { URL(string: $0) }.flatMap { ["https", "http"].contains($0.scheme ?? "") ? $0 : nil }
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(line.label).font(.system(size: 9.5, weight: .medium)).foregroundStyle(p.dim.opacity(0.85))
                .padding(.horizontal, 5).frame(height: 15)
                .background(RoundedRectangle(cornerRadius: 4).fill(p.fg.opacity(0.06)))
            Text(line.text).font(.system(size: 11.5)).foregroundStyle(hover && link != nil ? p.fg.opacity(0.9) : p.dim)
                .underline(hover && link != nil, color: p.dim.opacity(0.5))
                .lineLimit(2).truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
            if link != nil {
                Image(systemName: "arrow.up.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(p.dim.opacity(0.7))
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 34).padding(.trailing, 16).padding(.bottom, 7)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { if let link { NSWorkspace.shared.open(link) } }
        .help(link.map { "Opens \($0.host ?? $0.absoluteString) in your browser. Kaimara Pro removes this line." }
              ?? "Shown on the free plan. Chosen without looking at your code or prompts.")
        .animation(Motion.quick, value: hover)
        .transition(.opacity)
    }
}

/// Claude Code's permission question, with the terminal's three answers:
/// yes; yes and don't ask again (its own suggestion); no, and say what to do instead.
struct PermissionCard: View {
    let request: PermissionRequest
    let answer: (PermissionDecision) -> Void
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore
    @State private var feedback = ""
    @State private var showFeedback = false

    var body: some View {
        let p = theme.palette
        let call = ToolCall(id: request.toolUseID ?? request.id, name: request.toolName, input: request.input)
        let d = ToolDisplay.make(call, root: agent.workspace.root)
        VStack(alignment: .leading, spacing: 10) {
            Text(question(d)).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.fg)
            preview(call, d)
            VStack(alignment: .leading, spacing: 4) {
                choice("1", "Yes") { answer(.allow(remember: [])) }
                    .keyboardShortcut(.return, modifiers: [])
                if let (label, rules) = remember {
                    choice("2", label) { answer(.allow(remember: rules)) }
                }
                choice(remember == nil ? "2" : "3", "No, and tell Claude what to do differently") {
                    withAnimation(Motion.quick) { showFeedback = true }
                }
                if showFeedback {
                    HStack(spacing: 6) {
                        QuietField(prompt: "What should Claude do instead?", symbol: "text.bubble", text: $feedback) {
                            answer(.deny(message: feedback))
                        }
                        QuietButton(title: "Send") { answer(.deny(message: feedback)) }
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(p.panelBG))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(p.tint.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .background {
            Button("") { answer(.deny(message: "The user declined.")) }.keyboardShortcut(.escape, modifiers: []).hidden()
        }
    }

    private func question(_ d: ToolDisplay) -> String {
        switch d.title {
        case "Bash": return "Run this command?"
        case "Update": return "Make this edit to \(d.argument)?"
        case "Write": return "Create \(d.argument)?"
        case "Fetch": return "Fetch \(d.argument)?"
        default: return "Allow \(d.title)\(d.argument.isEmpty ? "" : " (\(d.argument))")?"
        }
    }

    @ViewBuilder private func preview(_ call: ToolCall, _ d: ToolDisplay) -> some View {
        let p = theme.palette
        if let diff = ToolDisplay.diff(call), !diff.isEmpty {
            // Short diffs at their own height; long ones scroll.
            if diff.count <= 10 { DiffBlock(lines: diff) }
            else { ScrollView { DiffBlock(lines: diff) }.frame(height: 180) }
        } else if d.title == "Bash" {
            Text(request.input["command"]?.stringValue ?? d.argument)
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(p.fg)
                .textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(0.05)))
            if let desc = request.input["description"]?.stringValue {
                Text(desc).font(.system(size: 11.5)).foregroundStyle(p.dim)
            }
        } else if let desc = request.description {
            Text(desc).font(.system(size: 11.5)).foregroundStyle(p.dim)
        }
    }

    /// Claude Code's own "don't ask again" suggestion, worded for people.
    private var remember: (String, [JSONValue])? {
        guard !request.suggestions.isEmpty else { return nil }
        for s in request.suggestions {
            if s["type"]?.stringValue == "setMode", s["mode"]?.stringValue == "acceptEdits" {
                return ("Yes, and allow all edits during this session", request.suggestions)
            }
            if s["type"]?.stringValue == "addRules" {
                let rules = (s["rules"]?.arrayValue ?? []).compactMap { r -> String? in
                    guard let t = r["toolName"]?.stringValue else { return nil }
                    return r["ruleContent"]?.stringValue.map { "\(t)(\($0))" } ?? t
                }
                let scope = s["destination"]?.stringValue == "session" ? "this session" : "this project"
                return ("Yes, and don't ask again for \(rules.isEmpty ? request.toolName : rules.joined(separator: ", ")) in \(scope)", request.suggestions)
            }
        }
        return ("Yes, and don't ask again", request.suggestions)
    }

    private func choice(_ n: String, _ title: String, action: @escaping () -> Void) -> some View {
        ChoiceRow(number: n, title: title, action: action)
    }
}

private struct ChoiceRow: View {
    let number: String
    let title: String
    let action: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        Button(action: action) {
            HStack(spacing: 8) {
                Text(number).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(hover ? p.tint : p.dim)
                    .frame(width: 16)
                Text(title).font(.system(size: 12.5)).foregroundStyle(p.fg)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(p.tint.opacity(hover ? 0.12 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .keyboardShortcut(KeyEquivalent(Character(number)), modifiers: [])
    }
}
