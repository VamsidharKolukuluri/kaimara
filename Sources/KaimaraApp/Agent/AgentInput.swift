import Agent
import AppKit
import EditorCore
import SwiftUI

/// The prompt box: mode switch, @ file picker, / commands, send / stop.
struct AgentInput: View {
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore
    @FocusState private var focused: Bool
    @State private var highlighted = 0

    enum Suggestion: Hashable {
        case file(String), command(String, String)
        var insert: String {
            switch self { case .file(let p): "@" + p + " "; case .command(let n, _): n + " " }
        }
    }

    /// The word being typed (after the last space or newline).
    private var token: Substring {
        let d = agent.draft
        guard let i = d.lastIndex(where: { $0 == " " || $0 == "\n" }) else { return d[...] }
        return d[d.index(after: i)...]
    }

    private var suggestions: [Suggestion] {
        let t = token
        if t.hasPrefix("@") {
            let q = String(t.dropFirst())
            if q.isEmpty { return agent.fileList.prefix(8).map { .file($0) } }
            return FuzzyMatch.rank(q, agent.fileList, limit: 8) { $0 }.map { .file($0.0) }
        }
        if t.hasPrefix("/"), t.startIndex == agent.draft.startIndex {
            let ours = AgentModel.slashCommands.filter { $0.name.hasPrefix(t.lowercased()) }.map { Suggestion.command($0.name, $0.help) }
            // With Claude, its own commands too (built-in, custom, skills), as in its terminal.
            guard agent.config.kind == .claudeCode else { return ours }
            let taken = Set(AgentModel.slashCommands.map(\.name))
            let theirs = agent.claudeCommands.map { "/" + $0 }
                .filter { $0.lowercased().hasPrefix(t.lowercased()) && !taken.contains($0) }
                .prefix(30).map { Suggestion.command($0, "Claude Code") }
            return Array((ours + theirs).prefix(40))
        }
        return []
    }

    var body: some View {
        let p = theme.palette
        let list = suggestions
        VStack(alignment: .leading, spacing: 0) {
            if !list.isEmpty {
                SuggestionList(items: list, highlighted: min(highlighted, list.count - 1)) { accept($0) }
                    .padding(.horizontal, 10).padding(.top, 8)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            TextField("Ask, @ to attach a file, / for commands", text: $agent.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...8)
                .focused($focused)
                .onSubmit(send)
                .onKeyPress(.escape) {
                    // Esc interrupts a running turn, as in Claude Code's terminal.
                    guard agent.isRunning, agent.pendingPermission == nil else { return .ignored }
                    agent.stop()
                    return .handled
                }
                .onKeyPress(.upArrow) { move(-1, list) }
                .onKeyPress(.downArrow) { move(1, list) }
                .onKeyPress(.tab) { list.isEmpty ? .ignored : { accept(list[min(highlighted, list.count - 1)]); return .handled }() }
                .onKeyPress(.return) {
                    // Return picks a suggestion when the list is open; otherwise it sends (Option-Return: new line).
                    guard !list.isEmpty else { return .ignored }
                    accept(list[min(highlighted, list.count - 1)]); return .handled
                }
                .onKeyPress(.escape) { list.isEmpty ? .ignored : { agent.draft.removeLast(token.count); return .handled }() }
                .onChange(of: agent.draft) { highlighted = 0; if token.hasPrefix("@") { agent.loadFileList() } }
                .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            HStack(spacing: 8) {
                QuietSegments(options: AgentMode.allCases.map { m in
                    .init(m, title: m.label, help: help(m))
                }, selection: $agent.mode)
                QuietButton(symbol: "at", help: "Attach a file (or ⌘L for the selection)") {
                    if !agent.draft.isEmpty && !agent.draft.hasSuffix(" ") { agent.draft += " " }
                    agent.draft += "@"; agent.loadFileList(); focused = true
                }
                Spacer()
                if agent.isRunning {
                    Button { agent.stop() } label: {
                        Image(systemName: "stop.fill").font(.system(size: 10)).foregroundStyle(p.fg)
                            .frame(width: 26, height: 26).background(Circle().fill(p.fg.opacity(0.1)))
                    }
                    .buttonStyle(.plain).help("Stop")
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(agent.draft.isEmpty ? p.dim : Color(nsColor: p.background))
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(agent.draft.isEmpty ? p.fg.opacity(0.08) : p.tint))
                    }
                    .buttonStyle(.plain).disabled(agent.draft.isEmpty).help("Send  ⏎")
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 10)
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(p.fg.opacity(focused ? 0.045 : 0.03)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(focused ? p.tint.opacity(0.35) : p.hairline, lineWidth: 1))
        .padding(10)
        .animation(Motion.quick, value: list.count)
        .animation(Motion.quick, value: focused)
                .onChange(of: agent.focusRequest) {
            focused = true
            // Focusing selects all the text; put the caret at the end instead, so typing adds to it.
            DispatchQueue.main.async {
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.string == agent.draft {
                    editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                }
            }
        }
    }

    private func help(_ m: AgentMode) -> String {
        switch m {
        case .agent: "Edits files and runs commands (with your approval)"
        case .plan: "Reads the code and proposes a plan; changes nothing"
        case .ask: "Answers questions; changes nothing"
        }
    }

    private func move(_ d: Int, _ list: [Suggestion]) -> KeyPress.Result {
        guard !list.isEmpty else { return .ignored }
        highlighted = (highlighted + d + list.count) % list.count
        return .handled
    }

    private func accept(_ s: Suggestion) {
        agent.draft.removeLast(token.count)
        agent.draft += s.insert
        highlighted = 0
        focused = true
    }

    private func send() {
        guard !agent.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = agent.draft
        agent.draft = ""
        agent.send(text)
    }
}

private struct SuggestionList: View {
    let items: [AgentInput.Suggestion]
    let highlighted: Int
    let pick: (AgentInput.Suggestion) -> Void
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(items.enumerated()), id: \.element) { i, s in
                HStack(spacing: 8) {
                    switch s {
                    case .file(let path):
                        Image(systemName: "doc.text").font(.system(size: 10)).foregroundStyle(p.dim)
                        Text((path as NSString).lastPathComponent).font(.system(size: 12, weight: .medium)).foregroundStyle(p.fg)
                        Text((path as NSString).deletingLastPathComponent).font(.system(size: 11)).foregroundStyle(p.dim)
                            .lineLimit(1).truncationMode(.head)
                    case .command(let name, let help):
                        Text(name).font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(p.fg)
                        Text(help).font(.system(size: 11)).foregroundStyle(p.dim).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(i == highlighted ? p.tint.opacity(0.14) : .clear))
                .contentShape(Rectangle())
                .onTapGesture { pick(s) }
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: p.panel)))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(p.hairline))
    }
}

// MARK: Replies

/// An assistant reply: Markdown text (inline styles, headings, bullets) and
/// fenced code blocks with Copy and Insert.
struct AssistantMessage: View {
    let text: String
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore

    typealias Segment = ReplyText.Segment

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(ReplyText.segments(text).enumerated()), id: \.offset) { _, seg in
                switch seg {
                case .text(let t): prose(t)
                case .code(let lang, let code): CodeBlock(language: lang, code: code, agent: agent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func prose(_ t: String) -> some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(t.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Color.clear.frame(height: 2)
                } else if let h = heading(trimmed) {
                    Text(inline(h)).font(.system(size: 13.5, weight: .semibold)).padding(.top, 4)
                } else if let item = bullet(line) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.marker).foregroundStyle(p.dim).frame(minWidth: 10, alignment: .trailing)
                        Text(inline(item.text))
                    }
                    .padding(.leading, CGFloat(item.indent) * 10)
                } else {
                    Text(inline(line))
                }
            }
        }
        .font(.system(size: 13))
        .lineSpacing(2.5)
        .textSelection(.enabled)
    }

    private func inline(_ s: String) -> AttributedString {
        var a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
        for run in a.runs where run.inlinePresentationIntent?.contains(.code) == true {
            a[run.range].font = .system(size: 12, design: .monospaced)
            a[run.range].backgroundColor = theme.palette.fg.opacity(0.07)
        }
        return a
    }

    private func heading(_ t: String) -> String? {
        guard t.hasPrefix("#") else { return nil }
        let rest = t.drop { $0 == "#" }
        return rest.hasPrefix(" ") ? String(rest.dropFirst()) : nil
    }

    private func bullet(_ line: String) -> (marker: String, text: String, indent: Int)? {
        let indent = line.prefix { $0 == " " }.count / 2
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("- ") || t.hasPrefix("* ") { return ("•", String(t.dropFirst(2)), indent) }
        if let dot = t.firstIndex(of: "."), t[..<dot].allSatisfy(\.isNumber), !t[..<dot].isEmpty, t[t.index(after: dot)...].hasPrefix(" ") {
            return (String(t[...dot]), String(t[t.index(dot, offsetBy: 2)...]), indent)
        }
        return nil
    }
}

private struct CodeBlock: View {
    let language: String
    let code: String
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore
    @State private var copied = false

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(language.isEmpty ? "code" : language).font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.dim)
                Spacer()
                QuietButton(title: copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                }
                QuietButton(title: "Insert", symbol: "text.insert", help: "Insert at the cursor in the editor") { agent.insertIntoEditor(code) }
                    .disabled(agent.workspace.activeDocument?.controller == nil)
            }
            .padding(.leading, 10).padding(.trailing, 2).frame(height: 28)
            Rectangle().fill(p.hairline).frame(height: 1)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(p.fg)
                    .textSelection(.enabled).fixedSize(horizontal: true, vertical: false)
                    .padding(10)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.hairline))
    }
}

/// A quiet button that opens a small menu of choices (provider, model).
struct QuietMenuButton: View {
    typealias Item = (title: String, checked: Bool, action: () -> Void)
    let title: String
    var dim = false
    /// Items in sections; a section's title is shown as a small header.
    let sections: [(title: String?, items: [Item])]

    init(title: String, dim: Bool = false, items: [Item]) {
        self.title = title; self.dim = dim; self.sections = [(nil, items)]
    }

    init(title: String, dim: Bool = false, sections: [(title: String?, items: [Item])]) {
        self.title = title; self.dim = dim; self.sections = sections
    }
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        Button(action: show) {
            HStack(spacing: 4) {
                Text(title).font(.system(size: 12)).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(p.dim)
            }
            .foregroundStyle(dim ? p.dim : p.fg)
            .padding(.horizontal, 7).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(hover ? 0.06 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .fixedSize()
    }

    private func show() {
        let menu = NSMenu()
        for (i, section) in sections.enumerated() where !section.items.isEmpty {
            if i > 0, !menu.items.isEmpty { menu.addItem(.separator()) }
            if let t = section.title { menu.addItem(NSMenuItem.sectionHeader(title: t)) }
            for it in section.items {
                let mi = NSMenuItem(title: it.title, action: #selector(MenuTarget.run(_:)), keyEquivalent: "")
                mi.target = MenuTarget.shared
                mi.state = it.checked ? .on : .off
                mi.representedObject = it.action
                menu.addItem(mi)
            }
        }
        guard let event = NSApp.currentEvent, let view = event.window?.contentView else { return }
        menu.popUp(positioning: nil, at: view.convert(event.locationInWindow, from: nil), in: view)
    }
}
