import Agent
import AppKit
import GitKit
import Providers
import SwiftUI

/// One entry in the agent transcript.
struct ChatItem: Identifiable {
    enum Kind {
        case user(String)
        case assistant(String)
        case tool(ToolCall, ToolOutput?)
        case review(TurnReview)
        case error(String)
        /// What the model shared of its thinking (Claude Code).
        case thinking(String)
    }
    let id = UUID()
    var kind: Kind
}

/// Asks the user in the panel before `run_command` executes.
final class PanelApproval: ApprovalHandler, @unchecked Sendable {
    weak var model: AgentModel?
    func approve(_ request: ApprovalRequest) async -> Bool {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                guard let model = self.model else { cont.resume(returning: false); return }
                if request.toolName == "run_command", model.alwaysAllowed.contains(request.summary) {
                    cont.resume(returning: true); return
                }
                model.pendingApproval = (request, { cont.resume(returning: $0) })
            }
        }
    }
}

/// The running turn, for the status line ("✻ Thinking… (12s · esc to interrupt)").
struct TurnActivity: Equatable {
    enum Phase: Equatable { case working, thinking, tool(String), waiting }
    var started: Date?
    var phase: Phase = .working
    var thinkingTokens = 0
    var outputTokens = 0
    var model: String?
}

@MainActor
final class AgentModel: ObservableObject {
    unowned let workspace: WorkspaceModel
    @Published var items: [ChatItem] = []
    @Published var isRunning = false
    @Published var checkpoints: [Checkpoint] = []
    @Published var meter = UsageMeter()
    /// What the last request sent in, for the context meter (not known for Claude Code, which reports a turn's total).
    @Published private(set) var contextTokens = 0
    /// The tip or sponsor line of the running turn (free plan).
    @Published private(set) var sponsor: SponsorLine?
    @Published var providers: [ProviderConfig]
    @Published var selectedID: String { didSet { UserDefaults.standard.set(selectedID, forKey: "agent.provider"); session = nil } }
    @Published var pendingApproval: (ApprovalRequest, (Bool) -> Void)?
    /// A permission question from Claude Code, answered in the panel as in its terminal UI.
    @Published var pendingPermission: (PermissionRequest, (PermissionDecision) -> Void)?
    /// Live progress of the running turn (the status line under the transcript).
    @Published private(set) var activity = TurnActivity()
    /// Plan usage reported by Claude Code (subscription windows).
    @Published private(set) var rateLimit: RateLimit?
    /// Slash commands Claude Code offers (built-in, custom, skills).
    @Published private(set) var claudeCommands: [String] = []
    /// Tool calls made inside a subagent, by call id → parent call id.
    @Published private(set) var toolParents: [String: String] = [:]
    /// The Claude Code process for this conversation (kept across turns).
    private var claudeProvider: ClaudeCodeProvider?
    /// Claude Code's session id, carried across a provider rebuild or a resume.
    private var claudeSessionID: String?
    /// Exact commands the user said to run without asking again, this session.
    @Published var alwaysAllowed: Set<String> = []
    /// Agent edits and runs commands; Plan and Ask only read.
    @Published var mode: AgentMode = AgentMode(rawValue: UserDefaults.standard.string(forKey: "agent.mode") ?? "") ?? .agent {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "agent.mode") }
    }
    /// The prompt being typed (here so ⌘L and slash commands can change it).
    @Published var draft = ""
    /// Bumped to ask the panel to focus its input.
    @Published var focusRequest = 0
    /// Workspace files for the @ picker, loaded on first use.
    @Published private(set) var fileList: [String] = []
    private var sessionReadOnly = false
    /// Saved conversations for this project, newest first.
    @Published private(set) var savedConversations: [ConversationStore.Summary] = []
    /// The conversation being shown (saved after every turn).
    private(set) var conversation: Conversation?
    private lazy var conversationStore = ConversationStore(project: workspace.root)
    /// History to load into the session before its next turn (after a resume or a new session).
    private var pendingRestore: (messages: [ChatMessage], turns: Int)?
    /// The mode the latest turn ran in (a Plan turn offers "Implement this plan").
    @Published private(set) var lastTurnMode: AgentMode = .agent
    /// Hunks the user accepted, keyed by ReviewController.key.
    @Published var accepted: Set<String> = []
    /// Current pending diffs per turn (after accepts/rejects).
    @Published var pending: [Int: [FileDiff]] = [:]
    @Published var rewoundTo: Int?
    /// Send what the user is looking at (file, selection, tabs, changes) with each message.
    @Published var includeContext = UserDefaults.standard.object(forKey: "agent.includeContext") as? Bool ?? true {
        didSet { UserDefaults.standard.set(includeContext, forKey: "agent.includeContext") }
    }

    /// Every turn's review, so pending hunks can be acted on from the editor.
    private(set) var reviews: [Int: TurnReview] = [:]

    let secrets: SecretStore = KeychainSecretStore()
    private var session: AgentSession?
    private var runTask: Task<Void, Never>?
    private let approval = PanelApproval()
    private var textBuffer = ""
    private var flushScheduled = false

    init(workspace: WorkspaceModel) {
        self.workspace = workspace
        if let data = UserDefaults.standard.data(forKey: "agent.providers"),
           let saved = try? JSONDecoder().decode([ProviderConfig].self, from: data) {
            // Built-ins keep their current names and order (with the user's
            // model choice); custom entries follow.
            providers = ProviderConfig.defaults.map { d in
                var c = d
                if let s = saved.first(where: { $0.id == d.id }) { c.model = s.model; c.completionModel = s.completionModel }
                return c
            } + saved.filter { s in !ProviderConfig.defaults.contains { $0.id == s.id } }
        } else {
            providers = ProviderConfig.defaults
        }
        selectedID = UserDefaults.standard.string(forKey: "agent.provider") ?? "demo"
        approval.model = self
        loadCheckpoints()
    }

    var config: ProviderConfig { providers.first { $0.id == selectedID } ?? providers[0] }
    var store: CheckpointStore? { workspace.git.map { CheckpointStore(git: $0) } }

    func saveProviders() {
        UserDefaults.standard.set(try? JSONEncoder().encode(providers), forKey: "agent.providers")
        session = nil
    }

    func setModel(_ model: String) {
        guard let i = providers.firstIndex(where: { $0.id == selectedID }) else { return }
        providers[i].model = model
        saveProviders()
    }

    // MARK: Turns

    func send(_ prompt: String) {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        // Kaimara's own commands; anything else starting with "/" goes to Claude Code as typed.
        if text.hasPrefix("/"), runSlashCommand(text) { return }
        let cfg = config
        // Claude Code switches mode in place (plan ↔ default), as Shift-Tab does in its terminal.
        claudeProvider?.permissionMode = mode.canEdit ? "default" : "plan"
        do {
            if session == nil {
                sessionReadOnly = !mode.canEdit
                let provider = try cfg.makeProvider(secrets: secrets, workspace: workspace.root, readOnly: sessionReadOnly)
                claudeProvider?.shutdown()
                claudeProvider = nil
                if let cc = provider as? ClaudeCodeProvider {
                    cc.sessionID = claudeSessionID
                    cc.permissionHandler = { [weak self] req in await self?.askPermission(req) ?? .deny(message: "Kaimara closed.") }
                    claudeProvider = cc
                }
                var tools = ToolRegistry()
                // Approved commands run in the terminal panel, in plain view.
                tools.register(RunCommandTool(timeout: 600, runner: TerminalCommandRunner(terminal: workspace.terminal)))
                let s = AgentSession(workspace: Workspace(root: workspace.root), provider: provider, model: cfg.model,
                                     tools: tools, approval: approval)
                // A new provider or mode keeps the conversation so far.
                if let c = conversation { pendingRestore = (c.messages, c.turns) }
                session = s
            }
        } catch {
            items.append(ChatItem(kind: .error("\(error)")))
            return
        }
        guard let session else { return }
        items.append(ChatItem(kind: .user(text)))
        isRunning = true
        rewoundTo = nil
        var context = includeContext ? currentContext() : EditorContext()
        context.attachments = Mentions.attachments(for: Mentions.parse(text), in: Workspace(root: workspace.root))
        let mode = self.mode
        lastTurnMode = mode
        let restore = pendingRestore
        pendingRestore = nil
        activity = TurnActivity(started: Date())
        sponsor = PlanStore.shared.nextSponsorLine()
        runTask = Task {
            await session.setMode(mode)
            if let r = restore { await session.restore(r.messages, turn: r.turns) }
            for await event in session.send(text, context: context.isEmpty ? nil : context) { handle(event) }
            flushText()
            isRunning = false
            activity = TurnActivity()
            if let id = claudeProvider?.sessionID { claudeSessionID = id }
            loadCheckpoints()
            workspace.scheduleStatus()
            await saveConversation(session: session, firstPrompt: text)
        }
    }

    // MARK: Conversation history

    private func saveConversation(session: AgentSession, firstPrompt: String) async {
        let messages = await session.history
        let turns = await session.turn
        var c = conversation ?? Conversation(title: Conversation.title(from: firstPrompt), providerID: config.id,
                                             model: config.model, turns: 0, messages: [], transcript: [])
        c.messages = messages
        c.turns = turns
        c.updated = Date()
        c.providerID = config.id
        c.model = config.model
        if let id = claudeSessionID { c.externalSessionID = id }
        c.transcript = items.compactMap { item -> Conversation.Entry? in
            switch item.kind {
            case .user(let t): .user(t)
            case .assistant(let t): .assistant(t)
            case .tool(let call, let out): .tool(call, out)
            case .error(let e): .error(e)
            case .review(let r): .changes(turn: r.turn, files: r.files.map(\.path))
            case .thinking: nil
            }
        }
        conversation = c
        try? conversationStore.save(c)
        refreshConversations()
    }

    func refreshConversations() { savedConversations = conversationStore.list() }

    /// Opens a saved conversation: its transcript in the panel, its messages in the session.
    func resume(_ id: UUID) {
        guard !isRunning, let c = try? conversationStore.load(id) else { return }
        stop()
        conversation = c
        claudeSessionID = c.externalSessionID
        claudeProvider?.sessionID = c.externalSessionID
        claudeProvider?.shutdown()
        accepted = []; pending = [:]
        items = c.transcript.map { e in
            switch e {
            case .user(let t): ChatItem(kind: .user(t))
            case .assistant(let t): ChatItem(kind: .assistant(t))
            case .tool(let call, let out): ChatItem(kind: .tool(call, out))
            case .error(let t): ChatItem(kind: .error(t))
            case .changes(let turn, let files): ChatItem(kind: .assistant("_Turn \(turn) changed \(files.joined(separator: ", ")). Its checkpoint is in the stack on the right._"))
            }
        }
        pendingRestore = (c.messages, c.turns)
    }

    func deleteConversation(_ id: UUID) {
        conversationStore.delete(id)
        if conversation?.id == id { conversation = nil }
        refreshConversations()
    }

    func stop() { runTask?.cancel() }

    // MARK: Slash commands, mentions, ⌘L

    struct SlashCommand: Identifiable {
        let name: String, help: String
        var id: String { name }
    }
    static let slashCommands: [SlashCommand] = [
        .init(name: "/new", help: "Start a new conversation"),
        .init(name: "/agent", help: "Agent mode: edits files, runs commands with approval"),
        .init(name: "/plan", help: "Plan mode: reads, then proposes a plan"),
        .init(name: "/ask", help: "Ask mode: reads and answers, changes nothing"),
        .init(name: "/model", help: "Switch model, e.g. /model claude-sonnet-5-5"),
        .init(name: "/review", help: "Review the agent's changes"),
        .init(name: "/terminal", help: "Show the terminal"),
        .init(name: "/history", help: "Resume a past conversation"),
    ]

    /// Runs a slash command; false when the text isn't one (it is then sent as is).
    func runSlashCommand(_ text: String) -> Bool {
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch parts[0].lowercased() {
        case "/new", "/clear": newConversation()
        case "/agent": mode = .agent
        case "/plan": mode = .plan
        case "/ask": mode = .ask
        case "/model":
            guard !arg.isEmpty else { items.append(ChatItem(kind: .error("Usage: /model <name>. Now: \(config.model)"))); return true }
            setModel(arg)
        case "/review": workspace.show(.agentChanges)
        case "/terminal": if !workspace.terminal.visible { workspace.toggleTerminal() }
        case "/history":
            refreshConversations()
            if let latest = savedConversations.first(where: { $0.id != conversation?.id }) { resume(latest.id) }
        default: return false
        }
        return true
    }

    func loadFileList() {
        guard fileList.isEmpty else { return }
        let root = workspace.root
        Task {
            let files = await Task.detached(priority: .userInitiated) { (try? Workspace(root: root).listFiles(limit: 50_000)) ?? [] }.value
            fileList = files
        }
    }

    /// ⌘L: puts the selected lines (or the caret's line) into the prompt as an @-mention.
    func addSelectionToChat() {
        guard let doc = workspace.activeDocument, let c = doc.controller else { return }
        let sel = c.textView.selectedRange()
        let first = c.lineIndex.lineNumber(at: sel.location)
        var last = c.lineIndex.lineNumber(at: NSMaxRange(sel))
        if sel.length > 0, last > first, (c.text as NSString).character(at: NSMaxRange(sel) - 1) == 0x0A { last -= 1 }
        let token = Mentions.Mention(path: workspace.relativePath(doc.url), lines: sel.length > 0 ? first...last : nil).token
        if !draft.isEmpty && !draft.hasSuffix(" ") { draft += " " }
        draft += token + " "
        if workspace.rightPanel != .agent { withAnimation(Motion.panel) { workspace.rightPanel = .agent } }
        focusRequest += 1
    }

    /// A code block's Insert: at the caret (replacing the selection) of the active editor, as one undo step.
    func insertIntoEditor(_ code: String) {
        guard let c = workspace.activeDocument?.controller, c.inline == nil else { NSSound.beep(); return }
        let tv = c.textView
        tv.breakUndoCoalescing()
        tv.insertText(code, replacementRange: tv.selectedRange())
        tv.breakUndoCoalescing()
        c.undo.setActionName("Insert from Agent")
        c.focus()
    }

    /// After a plan: switch to Agent mode and carry it out.
    func implementPlan() {
        mode = .agent
        send("Implement the plan above.")
    }

    /// The chip's text: same facts as `currentContext()`, without copying any
    /// text (it re-renders as the caret moves, so it must stay cheap).
    func contextSummary() -> String {
        let ws = workspace
        var c = EditorContext(changes: ws.status.entries.filter { $0.kind != .ignored }.map(\.path))
        if ws.terminal.visible, ws.terminal.active?.kind == .shell { c.terminal = ("", "") }
        if let doc = ws.activeDocument, let ctl = doc.controller {
            c.activeFile = doc.url.lastPathComponent
            let sel = ctl.textView.selectedRange()
            c.caretLine = ctl.lineIndex.lineNumber(at: sel.location)
            if sel.length > 0, ctl.inline == nil {
                let first = ctl.lineIndex.lineNumber(at: sel.location)
                var last = ctl.lineIndex.lineNumber(at: NSMaxRange(sel))
                if last > first, (ctl.text as NSString).character(at: NSMaxRange(sel) - 1) == 0x0A { last -= 1 }
                c.selection = (String(repeating: "\n", count: last - first + 1), first)
            }
        }
        return c.summary
    }

    /// What the user is looking at right now. Reads only in-memory state
    /// (the active editor and the last git status), so it costs nothing.
    /// The visible shell's last lines ("fix this error" after a failed build).
    /// The Agent tab is left out: its commands' output already went to the model.
    func terminalContext() -> (title: String, text: String)? {
        let t = workspace.terminal
        guard t.visible, let tab = t.active, tab.kind == .shell else { return nil }
        let text = tab.recentText(maxLines: EditorContext.maxTerminalLines)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : (tab.title, text)
    }

    func currentContext() -> EditorContext {
        let ws = workspace
        var c = EditorContext()
        c.openFiles = ws.tabs.compactMap { if case .document(let u) = $0.content { return ws.relativePath(u) }; return nil }
        c.changes = ws.status.entries.filter { $0.kind != .ignored }.prefix(60).map { "\($0.badge) \($0.path)" }
        c.terminal = terminalContext()
        // While an inline edit shows a diff the buffer is not the file: name it, send no lines.
        guard let doc = ws.activeDocument, let ctl = doc.controller else { return c }
        c.activeFile = ws.relativePath(doc.url)
        c.language = doc.kind == .markdown ? "Markdown" : doc.language.displayName
        guard ctl.inline == nil else { return c }
        let ns = ctl.text as NSString
        let sel = ctl.textView.selectedRange()
        let lines = ctl.lineIndex
        c.caretLine = lines.lineNumber(at: sel.location)
        if sel.length > 0 {
            let r = InlineEdit.targetRange(in: ns, selection: sel)
            c.selection = (ns.substring(with: r), lines.lineNumber(at: r.location))
        } else if let caret = c.caretLine {
            let first = max(1, caret - 20), last = min(lines.lineCount, caret + 20)
            if let a = lines.range(ofLine: first), let b = lines.range(ofLine: last) {
                let text = ns.substring(with: NSRange(location: a.location, length: NSMaxRange(b) - a.location))
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { c.excerpt = (text, first) }
            }
        }
        return c
    }

    func newConversation() {
        stop()
        conversation = nil
        // A new Claude Code session too (the old one stays resumable from history).
        claudeSessionID = nil
        claudeProvider?.shutdown()
        claudeProvider?.sessionID = nil
        toolParents = [:]
        pendingRestore = ([], 0)
        items = []
        accepted = []
        pending = [:]
        let s = session
        Task { await s?.reset() }
    }

    private func handle(_ event: AgentEvent) {
        switch event {
        case .turnStarted:
            loadCheckpoints()
        case .textDelta(let t):
            // Coalesce token deltas into at most ~30 UI updates per second.
            textBuffer += t
            if !flushScheduled {
                flushScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.033) { [weak self] in self?.flushText() }
            }
        case .toolCall(let c):
            flushText()
            activity.phase = .tool(c.name)
            items.append(ChatItem(kind: .tool(c, nil)))
        case .toolResult(let id, let output):
            if let i = items.lastIndex(where: { if case .tool(let c, _) = $0.kind { return c.id == id }; return false }),
               case .tool(let c, _) = items[i].kind {
                items[i].kind = .tool(c, output)
            } else {
                // Claude Code reports results for tool calls it ran itself.
                items.append(ChatItem(kind: .tool(ToolCall(id: id, name: "tool", input: .null), output)))
            }
        case .usage(let u, let m):
            if m.totalTokens < meter.totalTokens { contextTokens = 0 }   // a new conversation
            meter = m
            activity.outputTokens += u.outputTokens
            if config.kind != .claudeCode, ContextWindow.filled(by: u) > 0 { contextTokens = ContextWindow.filled(by: u) }
        case .review(let r):
            flushText()
            pending[r.turn] = r.files
            reviews[r.turn] = r
            items.append(ChatItem(kind: .review(r)))
        case .error(let e):
            flushText()
            items.append(ChatItem(kind: .error(e)))
        case .turnFinished:
            flushText()
        case .activity(let a):
            apply(a)
        }
    }

    private func apply(_ a: ProviderActivity) {
        switch a {
        case .requesting:
            activity.phase = .working
        case .thinking(let n):
            activity.phase = .thinking
            activity.thinkingTokens = max(activity.thinkingTokens, n)
        case .thinkingText(let t):
            flushText()
            if case .thinking(let old)? = items.last?.kind { items[items.count - 1].kind = .thinking(old + t) }
            else { items.append(ChatItem(kind: .thinking(t))) }
        case .rateLimit(let r):
            rateLimit = r
        case .commands(let c):
            claudeCommands = c
        case .model(let m):
            activity.model = m
        case .permission:
            break
        case .toolParent(let id, let parent):
            toolParents[id] = parent
        }
    }

    /// For a Claude plan: how much of the current usage window is used
    /// (cost in dollars means little on a subscription).
    var planUsageText: String {
        guard let r = rateLimit else { return "" }
        let window = ["five_hour": "5-hour", "seven_day": "weekly", "seven_day_opus": "weekly Opus"][r.window] ?? r.window
        if let u = r.utilization { return "\(Int((u * 100).rounded()))% of \(window) limit" }
        return r.status == "allowed" ? "" : "\(window) limit reached"
    }

    /// Steps a subagent took inside the Task call `id`.
    func children(of id: String) -> [ChatItem] {
        items.filter { if case .tool(let c, _) = $0.kind { return toolParents[c.id] == id }; return false }
    }

    /// Whether an item is drawn under its parent Task instead of at the top level.
    func isNested(_ item: ChatItem) -> Bool {
        if case .tool(let c, _) = item.kind { return toolParents[c.id] != nil }
        return false
    }

    /// Shows Claude Code's permission question and waits for the answer.
    private func askPermission(_ req: PermissionRequest) async -> PermissionDecision {
        await withCheckedContinuation { cont in
            activity.phase = .waiting
            pendingPermission = (req, { [weak self] decision in
                self?.pendingPermission = nil
                self?.activity.phase = .working
                cont.resume(returning: decision)
            })
        }
    }

    private func flushText() {
        flushScheduled = false
        guard !textBuffer.isEmpty else { return }
        let t = textBuffer
        textBuffer = ""
        if case .assistant(let s)? = items.last?.kind {
            items[items.count - 1].kind = .assistant(s + t)
        } else {
            items.append(ChatItem(kind: .assistant(t)))
        }
    }

    // MARK: Review

    func accept(_ hunk: Hunk, file: FileDiff, review: TurnReview) {
        accepted.insert(ReviewController.key(file.path, hunk))
        refreshPending(review)
    }

    func acceptAll(_ review: TurnReview) {
        for f in pending[review.turn] ?? [] { for h in f.hunks { accepted.insert(ReviewController.key(f.path, h)) } }
        pending[review.turn] = []
    }

    func reject(_ hunk: Hunk, file: FileDiff, review: TurnReview) {
        guard let store else { return }
        let rc = ReviewController(store: store)
        background {
            if file.isNewFile || file.isDeletedFile || file.isBinary { try rc.rejectFile(file.path, review: review) }
            else { try rc.reject(hunk, in: file) }
        } then: { self.refreshPending(review) }
    }

    /// One pending hunk with what is needed to keep or revert it.
    struct PendingHunk: Identifiable {
        let review: TurnReview
        let file: FileDiff
        let hunk: Hunk
        var id: String { "\(review.turn)#" + ReviewController.key(file.path, hunk) }
    }

    /// Pending hunks for a workspace-relative path, newest turn first, top to bottom.
    func pendingHunks(path: String) -> [PendingHunk] {
        pending.keys.sorted(by: >).flatMap { turn -> [PendingHunk] in
            guard let review = reviews[turn], let file = pending[turn]?.first(where: { $0.path == path }) else { return [] }
            return file.hunks.map { PendingHunk(review: review, file: file, hunk: $0) }
        }
    }

    /// Paths with pending hunks, in the order the turns touched them.
    var pendingFiles: [(turn: Int, file: FileDiff)] {
        pending.keys.sorted(by: >).flatMap { t in (pending[t] ?? []).map { (t, $0) } }
    }

    var pendingCount: Int { pending.values.reduce(0) { $0 + $1.reduce(0) { $0 + max(1, $1.hunks.count) } } }

    func keep(_ p: PendingHunk) { accept(p.hunk, file: p.file, review: p.review) }
    func revert(_ p: PendingHunk) { reject(p.hunk, file: p.file, review: p.review) }

    func keepFile(_ path: String) {
        let hunks = pendingHunks(path: path)
        for p in hunks { accepted.insert(ReviewController.key(p.file.path, p.hunk)) }
        for r in Set(hunks.map(\.review.turn)).compactMap({ reviews[$0] }) { refreshPending(r) }
    }

    /// Reverts every pending hunk of a file, bottom first so earlier hunks keep their line numbers.
    func revertFile(_ path: String) {
        guard let store else { return }
        let hunks = pendingHunks(path: path)
        guard !hunks.isEmpty else { return }
        let rc = ReviewController(store: store)
        background {
            for p in hunks.sorted(by: { $0.hunk.newStart > $1.hunk.newStart }) {
                if p.file.isNewFile || p.file.isDeletedFile || p.file.isBinary { try rc.rejectFile(p.file.path, review: p.review); break }
                try rc.reject(p.hunk, in: p.file)
            }
        } then: {
            for r in Set(hunks.map(\.review.turn)).compactMap({ self.reviews[$0] }) { self.refreshPending(r) }
        }
    }

    func keepAll() { for (_, f) in pendingFiles { keepFile(f.path) } }
    func revertAll() { for path in Set(pendingFiles.map(\.file.path)) { revertFile(path) } }

    /// Re-reads pending hunks of every turn that still has some (after the user saves a file).
    func refreshAllPending() {
        for (turn, files) in pending where !files.isEmpty { if let r = reviews[turn] { refreshPending(r) } }
    }

    func refreshPending(_ review: TurnReview) {
        guard let store else { return }
        let acc = accepted
        Task {
            let files = await Task.detached { try? ReviewController(store: store).pending(review, accepted: acc) }.value
            pending[review.turn] = files ?? []
        }
    }

    // MARK: Checkpoints

    func loadCheckpoints() {
        guard let store else { return }
        Task {
            let list = await Task.detached { (try? store.list()) ?? [] }.value
            withAnimation(Motion.reduce ? nil : .spring(response: 0.45, dampingFraction: 0.7)) { checkpoints = list }
        }
    }

    func rewind(to checkpoint: Checkpoint) {
        guard let store, !isRunning else { return }
        background { _ = try store.rewind(to: checkpoint) } then: {
            self.rewoundTo = checkpoint.number
            self.loadCheckpoints()
            self.workspace.scheduleStatus()
            for (turn, _) in self.pending { self.pending[turn] = [] }
        }
    }

    private func background(_ work: @escaping @Sendable () throws -> Void, then done: @escaping @MainActor () -> Void) {
        Task {
            let err: String? = await Task.detached { do { try work(); return nil } catch { return "\(error)" } }.value
            if let err { items.append(ChatItem(kind: .error(err))) }
            done()
        }
    }

    var costText: String {
        let tokens = meter.totalTokens
        guard tokens > 0 else { return "" }
        let cost = meter.totalCostUSD
        let t = tokens >= 1000 ? String(format: "%.1fk tokens", Double(tokens) / 1000) : "\(tokens) tokens"
        return meter.hasUnpricedUsage && cost == 0 ? t : t + String(format: " · $%.4f", cost)
    }
}
