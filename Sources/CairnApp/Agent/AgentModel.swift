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
                model.pendingApproval = (request, { cont.resume(returning: $0) })
            }
        }
    }
}

@MainActor
final class AgentModel: ObservableObject {
    unowned let workspace: WorkspaceModel
    @Published var items: [ChatItem] = []
    @Published var isRunning = false
    @Published var checkpoints: [Checkpoint] = []
    @Published var meter = UsageMeter()
    @Published var providers: [ProviderConfig]
    @Published var selectedID: String { didSet { UserDefaults.standard.set(selectedID, forKey: "agent.provider"); session = nil } }
    @Published var pendingApproval: (ApprovalRequest, (Bool) -> Void)?
    /// Hunks the user accepted, keyed by ReviewController.key.
    @Published var accepted: Set<String> = []
    /// Current pending diffs per turn (after accepts/rejects).
    @Published var pending: [Int: [FileDiff]] = [:]
    @Published var rewoundTo: Int?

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
            // Keep user edits, add any new built-in entries.
            providers = saved + ProviderConfig.defaults.filter { d in !saved.contains { $0.id == d.id } }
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
        let cfg = config
        do {
            if session == nil {
                let provider = try cfg.makeProvider(secrets: secrets, workspace: workspace.root)
                session = AgentSession(workspace: Workspace(root: workspace.root), provider: provider, model: cfg.model, approval: approval)
            }
        } catch {
            items.append(ChatItem(kind: .error("\(error)")))
            return
        }
        guard let session else { return }
        items.append(ChatItem(kind: .user(text)))
        isRunning = true
        rewoundTo = nil
        runTask = Task {
            for await event in session.send(text) { handle(event) }
            flushText()
            isRunning = false
            loadCheckpoints()
            workspace.scheduleStatus()
        }
    }

    func stop() { runTask?.cancel() }

    func newConversation() {
        stop()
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
            items.append(ChatItem(kind: .tool(c, nil)))
        case .toolResult(let id, let output):
            if let i = items.lastIndex(where: { if case .tool(let c, _) = $0.kind { return c.id == id }; return false }),
               case .tool(let c, _) = items[i].kind {
                items[i].kind = .tool(c, output)
            } else {
                // Claude Code reports results for tool calls it ran itself.
                items.append(ChatItem(kind: .tool(ToolCall(id: id, name: "tool", input: .null), output)))
            }
        case .usage(_, let m):
            meter = m
        case .review(let r):
            flushText()
            pending[r.turn] = r.files
            items.append(ChatItem(kind: .review(r)))
        case .error(let e):
            flushText()
            items.append(ChatItem(kind: .error(e)))
        case .turnFinished:
            flushText()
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
