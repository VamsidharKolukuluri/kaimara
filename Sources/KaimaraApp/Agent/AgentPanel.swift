import Agent
import GitKit
import Providers
import SwiftUI

struct AgentPanel: View {
    @ObservedObject private var accounts = AccountsModel.shared
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(spacing: 0) {
            PanelHeader(title: "Agent") {
                if agent.isRunning { BreathingDot(color: p.tint) }
                ConversationHistoryButton(agent: agent)
                Button { agent.newConversation() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.plain).foregroundStyle(p.dim).help("New conversation")
            }
            providerBar.padding(.horizontal, 16).padding(.bottom, 10)
            Rectangle().fill(p.hairline).frame(height: 1)
            HStack(alignment: .top, spacing: 0) {
                transcript
                if !agent.checkpoints.isEmpty {
                    StoneStack(agent: agent).padding(.top, 12).padding(.trailing, 10)
                }
            }
            if let pending = agent.pendingApproval {
                ApprovalCard(request: pending.0, answer: { ok in agent.pendingApproval = nil; pending.1(ok) },
                             always: { agent.alwaysAllowed.insert(pending.0.summary); agent.pendingApproval = nil; pending.1(true) })
                    .padding(12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let perm = agent.pendingPermission {
                PermissionCard(request: perm.0, answer: perm.1, agent: agent)
                    .padding(12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if agent.isRunning && agent.pendingPermission == nil && agent.pendingApproval == nil {
                StatusLine(agent: agent).transition(.opacity)
            }
            Rectangle().fill(p.hairline).frame(height: 1)
            ContextChip(agent: agent, ws: agent.workspace, caret: agent.workspace.caret, terminal: agent.workspace.terminal)
            AgentInput(agent: agent)
        }
        .animation(Motion.quick, value: agent.pendingApproval?.0.id)
        .animation(Motion.quick, value: agent.pendingPermission?.0.id)
        .animation(Motion.quick, value: agent.isRunning)
    }

    private var providerBar: some View {
        let p = theme.palette
        return HStack(spacing: 4) {
            QuietMenuButton(title: agent.config.name, sections: ProviderConfig.Group.allCases.map { g in
                (g.title, agent.providers.filter { $0.group == g }.map { cfg in
                    (cfg.name, cfg.id == agent.selectedID, { agent.selectedID = cfg.id })
                })
            } + [(nil, [("Accounts and API Keys…", false, { openSettings() })])])
            if !agent.config.suggestedModels.isEmpty && agent.config.kind != .demo {
                QuietMenuButton(title: agent.config.model, dim: true, items: agent.config.suggestedModels.map { m in
                    (m, m == agent.config.model, { agent.setModel(m) })
                })
            }
            Spacer()
            UsageMeterButton(agent: agent, plan: PlanStore.shared)
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if agent.items.isEmpty {
                        if case .none = ConnectCard.need(agent.config, accounts: accounts) {
                            EmptyState(icon: "sparkle", text: "Ask for a change. Every turn starts with a checkpoint, so you can always rewind.")
                        } else {
                            ConnectCard(agent: agent)
                        }
                    }
                    ForEach(agent.items.filter { !agent.isNested($0) }) { item in
                        ChatItemView(item: item, agent: agent)
                            .id(item.id)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }
                    if !agent.isRunning, agent.lastTurnMode == .plan, case .assistant? = agent.items.last?.kind {
                        QuietButton(title: "Implement this plan", symbol: "hammer") { agent.implementPlan() }
                            .help("Switch to Agent mode and carry out the plan")
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(14)
                .animation(Motion.quick, value: agent.items.count)
            }
            .onChange(of: agent.items.count) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: lastTextLength) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private var lastTextLength: Int {
        if case .assistant(let s)? = agent.items.last?.kind { return s.count }
        return 0
    }

}

struct BreathingDot: View {
    let color: Color
    @State private var on = false
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .opacity(on ? 1 : 0.35)
            .scaleEffect(on ? 1 : 0.8)
            .onAppear {
                guard !Motion.reduce else { on = true; return }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { on = true }
            }
    }
}

struct ChatItemView: View {
    let item: ChatItem
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        switch item.kind {
        case .user(let t):
            Text(t).font(.system(size: 13)).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(p.tint.opacity(0.1)))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant(let t):
            AssistantMessage(text: t, agent: agent)
        case .tool(let call, let output):
            StepView(call: call, output: output, agent: agent)
        case .review(let r):
            ReviewCard(review: r, agent: agent)
        case .error(let e):
            Text(e).font(.system(size: 12)).foregroundStyle(Color(nsColor: p.lane(4))).textSelection(.enabled)
        case .thinking(let t):
            ThinkingView(text: t)
        }
    }
}

struct ToolCard: View {
    let call: ToolCall
    let output: ToolOutput?
    @EnvironmentObject var theme: ThemeStore
    @State private var expanded = false

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 10)).foregroundStyle(p.tint)
                Text(call.name).font(.system(size: 11.5, weight: .medium))
                Text(summary).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.dim).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if output == nil { ProgressView().controlSize(.mini) }
                else if output?.isError == true { Image(systemName: "exclamationmark.circle").font(.system(size: 10)).foregroundStyle(Color(nsColor: p.lane(4))) }
            }
            if expanded, let output {
                ScrollView { Text(output.content).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.dim).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 160)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.035)))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(Motion.quick) { expanded.toggle() } }
    }

    private var icon: String {
        switch call.name {
        case "read_file": "doc.text"
        case "list_files": "folder"
        case "search_text": "magnifyingglass"
        case "propose_edit": "pencil"
        case "run_command": "terminal"
        default: "wrench.and.screwdriver"
        }
    }

    private var summary: String {
        if case .object(let o) = call.input {
            for k in ["path", "command", "query", "pattern"] { if case .string(let s)? = o[k] { return s } }
        }
        return ""
    }
}

/// The turn's edits as hunks; each can be kept or reverted.
struct ReviewCard: View {
    let review: TurnReview
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        let files = agent.pending[review.turn] ?? []
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(files.isEmpty ? "All changes reviewed" : "Review changes").font(.system(size: 12, weight: .semibold))
                Spacer()
                if !files.isEmpty {
                    HunkButton(title: "Open") { agent.workspace.show(.agentChanges) }
                        .help("Review these changes in the editor  ⇧⌘R")
                    HunkButton(title: "Keep All") { agent.acceptAll(review) }
                }
            }
            ForEach(files) { file in
                VStack(alignment: .leading, spacing: 4) {
                    Text(file.path).font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.dim)
                    ForEach(file.hunks) { hunk in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text("+\(hunk.addedCount) −\(hunk.removedCount)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(p.dim)
                                Spacer()
                                HunkButton(title: "Revert") { agent.reject(hunk, file: file, review: review) }
                                HunkButton(title: "Keep") { agent.accept(hunk, file: file, review: review) }
                            }
                            .padding(6)
                            ForEach(Array(hunk.lines.filter { $0.kind != .context }.prefix(24).enumerated()), id: \.offset) { _, l in
                                DiffLineRow(line: l)
                            }
                        }
                        .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(0.03)))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).stroke(p.hairline))
        .animation(Motion.quick, value: files.map(\.hunks.count))
    }
}

struct ApprovalCard: View {
    let request: ApprovalRequest
    let answer: (Bool) -> Void
    var always: (() -> Void)?
    @EnvironmentObject var theme: ThemeStore
    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").font(.system(size: 11)).foregroundStyle(p.tint)
                Text("Run this command?").font(.system(size: 12, weight: .semibold))
            }
            Text(request.summary).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(0.05)))
            Text("It runs in the terminal panel, where you can watch, type into or stop it.")
                .font(.system(size: 11)).foregroundStyle(p.dim).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let always {
                    Button("Always", action: always)
                        .help("Run it, and don't ask again for this exact command until Kaimara quits")
                }
                Spacer()
                Button("Deny") { answer(false) }.keyboardShortcut(.cancelAction)
                Button("Run") { answer(true) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(p.panelBG).shadow(color: .black.opacity(0.08), radius: 8, y: 2))
    }
}

/// Checkpoints drawn as a small pile of stones: newest stone on top. Click a stone to rewind.
struct StoneStack: View {
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore
    @State private var selected: Checkpoint?

    var body: some View {
        let p = theme.palette
        let stones = Array(agent.checkpoints.sorted { $0.number > $1.number }.prefix(12))
        VStack(spacing: 2) {
            ForEach(Array(stones.enumerated()), id: \.element.number) { i, cp in
                let w = 12 + CGFloat(min(i, 6)) * 1.6
                Capsule()
                    .fill(agent.rewoundTo == cp.number ? p.tint : p.dim.opacity(0.35 + 0.05 * Double(min(i, 6))))
                    .frame(width: w, height: 7)
                    .help("#\(cp.number) \(cp.label)")
                    .onTapGesture { selected = cp }
                    .transition(.asymmetric(insertion: .offset(y: -14).combined(with: .opacity), removal: .opacity))
            }
        }
        .frame(width: 26)
        .popover(item: $selected) { cp in
            VStack(alignment: .leading, spacing: 8) {
                Text("Checkpoint #\(cp.number)").font(.system(size: 12, weight: .semibold))
                Text(cp.label).font(.system(size: 11.5)).foregroundStyle(.secondary).frame(maxWidth: 260, alignment: .leading)
                Text(cp.date, style: .relative).font(.system(size: 11)).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Rewind Files Here") { agent.rewind(to: cp); selected = nil }
                        .disabled(agent.isRunning)
                }
                Text("Your current files are checkpointed first, so a rewind can be undone.")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).frame(maxWidth: 260, alignment: .leading)
            }
            .padding(14)
        }
    }
}

/// What will be attached to the next message; click to turn it off or on.
struct ContextChip: View {
    @ObservedObject var agent: AgentModel
    @ObservedObject var ws: WorkspaceModel
    /// Observed so the line number follows the caret.
    @ObservedObject var caret: CaretStatus
    /// Observed so "terminal" appears while a shell is showing.
    @ObservedObject var terminal: TerminalModel
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let summary = agent.contextSummary()
        if !summary.isEmpty {
            HStack(spacing: 6) {
                Button { agent.includeContext.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: agent.includeContext ? "text.badge.checkmark" : "text.badge.xmark")
                            .font(.system(size: 10))
                        Text(agent.includeContext ? summary : "No editor context")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(agent.includeContext ? p.fg.opacity(0.75) : p.dim)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(p.fg.opacity(hover ? 0.08 : 0.045)))
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 }
                .help(agent.includeContext
                      ? "Sent with your message: the file and lines you are on, open tabs and uncommitted changes. Click to leave it out."
                      : "Click to send what you are looking at with your message.")
                Spacer()
            }
            .padding(.horizontal, 12).padding(.top, 8)
        }
    }
}

/// The clock in the panel header: past conversations in this project, to resume or delete.
/// The conversation's running total in the header; a click opens the meter:
/// how full the context is, tokens and dollars by model, and (for fun) what
/// that comes to in water and electricity.
struct UsageMeterButton: View {
    @ObservedObject var agent: AgentModel
    @ObservedObject var plan: PlanStore
    @EnvironmentObject var theme: ThemeStore
    @State private var open = false
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let text = agent.config.kind == .claudeCode && !agent.planUsageText.isEmpty ? agent.planUsageText : agent.costText
        if !text.isEmpty {
            Button { open.toggle() } label: {
                Text(text).font(.system(size: 11)).foregroundStyle(hover || open ? p.fg.opacity(0.85) : p.dim).monospacedDigit()
                    .contentTransition(.numericText())
                    .padding(.horizontal, 6).frame(height: 20)
                    .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(hover || open ? 0.06 : 0)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .animation(Motion.quick, value: text)
            .animation(Motion.quick, value: hover)
            .help("What this conversation has used")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                UsageMeterView(agent: agent, plan: plan).environmentObject(theme)
            }
        }
    }
}

struct UsageMeterView: View {
    @ObservedObject var agent: AgentModel
    @ObservedObject var plan: PlanStore
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        let lines = agent.meter.byModel.sorted { $0.key < $1.key }
        let total = lines.reduce(Usage()) { $0 + $1.value.usage }
        VStack(alignment: .leading, spacing: 12) {
            Text("This conversation").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.dim)
            VStack(alignment: .leading, spacing: 5) {
                figure("Read", UsageFacts.tokens(total.inputTokens + total.cacheReadTokens + total.cacheWriteTokens) + " tokens",
                       note: total.cacheReadTokens > 0 ? "\(UsageFacts.tokens(total.cacheReadTokens)) from cache" : nil)
                figure("Written", UsageFacts.tokens(total.outputTokens) + " tokens")
                if agent.meter.totalCostUSD > 0 {
                    figure(agent.config.kind == .claudeCode ? "Worth" : "Cost", UsageFacts.dollars(agent.meter.totalCostUSD),
                           note: agent.config.kind == .claudeCode ? "covered by your plan" : agent.meter.hasUnpricedUsage ? "some models have no price" : "estimated")
                }
            }
            if plan.isPro {
                if agent.contextTokens > 0, let window = ContextWindow.tokens(for: agent.config.model) {
                    let fraction = min(1, Double(agent.contextTokens) / Double(window))
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Context").font(.system(size: 11.5)).foregroundStyle(p.dim)
                            Spacer()
                            Text("\(Int((fraction * 100).rounded()))% of \(UsageFacts.tokens(window))").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(p.fg.opacity(0.9))
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(p.fg.opacity(0.08))
                                Capsule().fill(fraction > 0.85 ? Color(nsColor: p.lane(4)) : p.tint.opacity(0.8))
                                    .frame(width: max(4, geo.size.width * fraction))
                            }
                        }
                        .frame(height: 4)
                    }
                }
                if lines.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(lines, id: \.key) { key, line in
                            HStack {
                                Text(key.split(separator: "/").last.map(String.init) ?? key).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.dim).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(UsageFacts.tokens(line.usage.inputTokens + line.usage.outputTokens + line.usage.cacheReadTokens + line.usage.cacheWriteTokens)
                                     + (line.costUSD.map { " · " + UsageFacts.dollars($0) } ?? ""))
                                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(p.fg.opacity(0.85))
                            }
                        }
                    }
                }
                Rectangle().fill(p.hairline).frame(height: 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Roughly, for fun").font(.system(size: 11)).foregroundStyle(p.dim)
                    fact("drop", UsageFacts.water(UsageFacts.waterML(total)))
                    fact("bolt", UsageFacts.energy(UsageFacts.energyWh(total)))
                }
            } else {
                Rectangle().fill(p.hairline).frame(height: 1)
                Text("Kaimara Pro adds how full the context is, a line per model, and what it all comes to in water and electricity.")
                    .font(.system(size: 11)).foregroundStyle(p.dim).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 290, alignment: .leading)
        .background(p.bg)
    }

    private func figure(_ label: String, _ value: String, note: String? = nil) -> some View {
        let p = theme.palette
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(.system(size: 11.5)).foregroundStyle(p.dim).frame(width: 54, alignment: .leading)
            Text(value).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.fg)
            if let note { Text(note).font(.system(size: 10.5)).foregroundStyle(p.dim) }
            Spacer(minLength: 0)
        }
    }

    private func fact(_ symbol: String, _ text: String) -> some View {
        let p = theme.palette
        return HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 10)).foregroundStyle(p.tint.opacity(0.9)).frame(width: 12)
            Text(text).font(.system(size: 11.5)).foregroundStyle(p.fg.opacity(0.9))
        }
    }
}

struct ConversationHistoryButton: View {
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore
    @State private var open = false

    var body: some View {
        let p = theme.palette
        Button { agent.refreshConversations(); open.toggle() } label: { Image(systemName: "clock.arrow.circlepath") }
            .buttonStyle(.plain).foregroundStyle(p.dim).help("Past conversations")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Conversations").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.dim)
                        .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 4)
                    if agent.savedConversations.isEmpty {
                        Text("Nothing yet. Conversations are saved after each turn.")
                            .font(.system(size: 12)).foregroundStyle(p.dim).padding(10)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(agent.savedConversations) { c in
                                ConversationRow(summary: c, current: agent.conversation?.id == c.id,
                                                open: { agent.resume(c.id); open = false },
                                                delete: { agent.deleteConversation(c.id) })
                            }
                        }
                        .padding(.horizontal, 4).padding(.bottom, 6)
                    }
                    .frame(maxHeight: 360)
                }
                .frame(width: 320)
                .background(p.panelBG)
            }
    }
}

private struct ConversationRow: View {
    let summary: ConversationStore.Summary
    let current: Bool
    let open: () -> Void
    let delete: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.title).font(.system(size: 12.5, weight: current ? .medium : .regular)).foregroundStyle(p.fg).lineLimit(1)
                HStack(spacing: 4) {
                    Text(summary.updated, style: .relative)
                    Text("ago ·")
                    Text("\(summary.turns) turn\(summary.turns == 1 ? "" : "s")")
                }
                .font(.system(size: 10.5)).foregroundStyle(p.dim)
            }
            Spacer(minLength: 4)
            if hover {
                Button(action: delete) { Image(systemName: "trash").font(.system(size: 10.5)).foregroundStyle(p.dim) }
                    .buttonStyle(.plain).help("Delete this conversation")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(current ? p.tint.opacity(0.12) : p.fg.opacity(hover ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { hover = $0 }
    }
}
