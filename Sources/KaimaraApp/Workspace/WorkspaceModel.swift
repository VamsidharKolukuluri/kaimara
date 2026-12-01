import AppKit
import Combine
import EditorCore
import GitKit
import SwiftUI

/// A lazily loaded node in the file tree: children are read on first expand.
@MainActor
final class FileNode: ObservableObject, Identifiable {
    let url: URL
    let isDirectory: Bool
    var id: URL { url }
    var name: String { url.lastPathComponent }
    @Published var children: [FileNode]?
    @Published var isExpanded = false

    init(url: URL, isDirectory: Bool) { self.url = url; self.isDirectory = isDirectory }

    static let hidden: Set<String> = [".git", ".DS_Store", ".build", ".swiftpm", "node_modules", "__pycache__", ".venv"]

    func loadChildren() {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)) ?? []
        let old = Dictionary((children ?? []).map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        children = urls.filter { !Self.hidden.contains($0.lastPathComponent) }
            .map { u in
                let dir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return old[u] ?? FileNode(url: u, isDirectory: dir)
            }
            .sorted { ($0.isDirectory ? 0 : 1, $0.name.lowercased()) < ($1.isDirectory ? 0 : 1, $1.name.lowercased()) }
    }

    /// Re-reads loaded directories whose contents may have changed.
    /// `dirs` are real paths (symlinks resolved), as FSEvents reports them;
    /// nil re-reads every loaded directory.
    func refresh(changed dirs: Set<String>?) {
        guard isDirectory, children != nil else { return }
        if dirs?.contains(realPath(url)) ?? true { loadChildren() }
        children?.forEach { $0.refresh(changed: dirs) }
    }
}

enum DocumentKind {
    case code, markdown, pdf, image, binary

    static func detect(_ url: URL) -> DocumentKind {
        switch url.pathExtension.lowercased() {
        case "md", "markdown", "mdown": .markdown
        case "pdf": .pdf
        case "png", "jpg", "jpeg", "gif", "heic", "tiff", "bmp", "webp", "icns": .image
        default: .code
        }
    }
}

/// An open file. Text documents own an `EditorController`, created on first display.
@MainActor
final class Document: ObservableObject, Identifiable {
    let url: URL
    var kind: DocumentKind
    let language: SourceLanguage
    var isLaTeX: Bool { language == .latex }
    /// The LaTeX build (preview and export), made on first use.
    lazy var latex = LaTeXBuild(doc: self)
    @Published var isDirty = false
    @Published var loadError: String?
    private(set) var controller: EditorController?
    private var savedText = ""
    /// Modification date at last load/save, to tell our own writes from external ones.
    private var diskDate: Date?

    var id: URL { url }
    var name: String { url.lastPathComponent }

    init(url: URL) {
        self.url = url
        kind = DocumentKind.detect(url)
        var lang = SourceLanguage.detect(fileName: url.lastPathComponent)
        if lang == .plainText, DocumentKind.detect(url) == .code, let fh = try? FileHandle(forReadingFrom: url) {
            // No known extension: look at the first 64 KB (shebang, JSON).
            if let head = try? fh.read(upToCount: 65_536), let s = String(data: head, encoding: .utf8) {
                lang = SourceLanguage.sniff(s)
            }
            try? fh.close()
        }
        language = lang
    }

    func editor(palette: Palette, glow: Bool) -> EditorController? {
        if let controller { return controller }
        guard kind == .code || kind == .markdown else { return nil }
        // Called while the view is drawn: a failure is noted once, after the pass, never again for the same reason
        // (publishing a change from inside a view update, every time, redraws without end).
        func fail(_ why: String) -> EditorController? {
            if loadError != why { DispatchQueue.main.async { [weak self] in if self?.loadError != why { self?.loadError = why } } }
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return fail("Couldn't read this file.") }
        if TextSearch.looksBinary(data) { kind = .binary; return nil }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return fail("This file isn't UTF-8 text.")
        }
        savedText = text
        diskDate = modificationDate()
        let c = EditorController(text: text, language: language, markdown: kind == .markdown, palette: palette, glow: glow)
        c.onTextChange = { [weak self, weak c] in
            guard let self, let c else { return }
            // Exact comparison for normal files (so undoing back to the saved
            // text clears the dot); large files just count as dirty.
            let ns = c.textView.string as NSString
            let saved = self.savedText as NSString
            let dirty = ns.length != saved.length || (ns.length < 300_000 ? !ns.isEqual(to: self.savedText) : true)
            if dirty != self.isDirty { self.isDirty = dirty }
            self.textChanged?()
        }
        c.agentChanges.isClean = { [weak self] in !(self?.isDirty ?? true) }
        controller = c
        return c
    }

    var textChanged: (() -> Void)?

    var text: String? { controller?.text ?? (try? String(contentsOf: url, encoding: .utf8)) }

    func save() throws {
        guard let controller else { return }
        // The buffer holds a diff while an inline edit is open: accept or reject first.
        if let inline = controller.inline { NSSound.beep(); inline.focus(); return }
        let text = controller.text
        try Data(text.utf8).write(to: url, options: .atomic)
        savedText = text
        diskDate = modificationDate()
        isDirty = false
    }

    private func modificationDate() -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Picks up external changes (agent edits, git checkouts). Clean buffers
    /// reload in place with a brief highlight on the changed lines; dirty
    /// buffers are left alone so no typing is ever lost.
    func reloadIfChangedOnDisk() {
        guard let controller, !isDirty, controller.inline == nil else { return }
        let date = modificationDate()
        guard date != diskDate else { return }
        diskDate = date
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8), text != savedText else { return }
        savedText = text
        controller.reload(text: text)
        textChanged?()
    }
}

enum TabContent: Equatable {
    case document(URL)
    case diff(path: String, staged: Bool)
    case commitDiff(oid: String, path: String)
    case history
    case agentChanges

    var title: String {
        switch self {
        case .document(let u): u.lastPathComponent
        case .diff(let p, let staged): (p as NSString).lastPathComponent + (staged ? " (staged)" : " (changes)")
        case .commitDiff(let oid, let p): (p as NSString).lastPathComponent + " @ " + oid.prefix(7)
        case .history: "History"
        case .agentChanges: "Agent Changes"
        }
    }
}

struct Tab: Identifiable, Equatable {
    let id = UUID()
    var content: TabContent
}

/// The open folder: file tree, tabs, documents, git state and panels.
@MainActor
final class WorkspaceModel: ObservableObject {
    let root: URL
    @Published var missingTool: MissingTool?
    private var runRecipes: [URL: RunRecipe.Recipe?] = [:]
    private(set) lazy var trace: TraceModel = { let t = TraceModel(); t.ws = self; return t }()
    private(set) lazy var debug: DebugModel = { let d = DebugModel(root: root); d.ws = self; return d }()
    let rootNode: FileNode
    let git: Git?
    @Published var tabs: [Tab] = []
    @Published var activeTab: UUID? {
        didSet { if activeTab != oldValue { DispatchQueue.main.async { [weak self] in self?.activeEditorChanged() } } }
    }
    @Published var documents: [URL: Document] = [:]
    @Published var status = RepoStatus()
    @Published var branches: [Branch] = []
    @Published var gitError: String?
    /// Separate object so caret moves re-render only the status bar.
    let caret = CaretStatus()
    @Published var showSidebar = true { didSet { if showSidebar != oldValue { refreshEditorHighlights() } } }
    /// What the left panel shows.
    @Published var sidebarMode: SidebarMode = .files { didSet { if sidebarMode != oldValue { refreshEditorHighlights() } } }
    var highlightRefresh: DispatchWorkItem?
    @Published var rightPanel: RightPanel? = nil { didSet { if oldValue == .debug || rightPanel == .debug { debug.syncMarks() } } }
    /// A file or folder name being typed in the file tree.
    @Published var naming: Naming?
    @Published var markdownMode: MarkdownMode = .split
    /// Bumped when refs or HEAD change, so the history view reloads.
    @Published var refsVersion = 0

    enum RightPanel { case git, agent, debug }
    enum SidebarMode: Hashable { case files, search }
    enum MarkdownMode: String, CaseIterable { case editor, split, preview }

    private var watcher: FileWatcher?
    private var agentPendingSub: AnyCancellable?
    private var statusTask: Task<Void, Never>?
    private var pendingStatus = false

    lazy var agent = AgentModel(workspace: self)
    lazy var terminal = TerminalModel(root: root)
    lazy var search: SearchModel = {
        let m = SearchModel(root: root)
        m.unsaved = { [weak self] in
            guard let self else { return [:] }
            var out: [String: String] = [:]
            // Every open editor's text: what the user sees, saved or not.
            for (url, d) in documents { if let c = d.controller { out[relativePath(url)] = c.text } }
            return out
        }
        m.onResults = { [weak self] in self?.refreshEditorHighlights() }
        return m
    }()
    lazy var find: FindModel = {
        let f = FindModel()
        f.onChange = { [weak self] in self?.refreshEditorHighlights() }
        return f
    }()

    /// ⇧⌘F: Search in the sidebar, focused; a selection in the editor becomes the query.
    func showSearch() {
        if let c = activeDocument?.controller {
            let sel = c.textView.selectedRange()
            if sel.length > 0, sel.length < 200 {
                let s = (c.text as NSString).substring(with: sel)
                if !s.contains("\n") {
                    // Never change a field's text under its active field editor.
                    if NSApp.keyWindow?.firstResponder is NSText { NSApp.keyWindow?.makeFirstResponder(nil) }
                    search.query = s
                }
            }
        }
        withAnimation(Motion.panel) {
            showSidebar = true
            sidebarMode = .search
        }
        search.focusRequest += 1
    }

    /// ⌃`: show and focus the terminal, or hide it when it has focus.
    func toggleTerminal() {
        terminal.toggle(editor: activeDocument?.controller?.textView)
    }

    /// The folder is being closed: end its shells, any program being debugged, and a trace in progress.
    func shutdown() {
        debug.stop()
        trace.clear()
        terminal.shutdown()
    }

    // MARK: Run

    /// How to run a document's file, if its language is known. Worked out
    /// once per file (the tab bar asks on every redraw): from the name, or for
    /// a file without a known extension, from a `#!` line on disk.
    func runRecipe(for doc: Document) -> RunRecipe.Recipe? {
        guard doc.kind == .code, !doc.isLaTeX else { return nil }
        if let known = runRecipes[doc.url] { return known }
        let name = doc.url.lastPathComponent
        var recipe = RunRecipe.recipe(fileName: name)
        if recipe == nil, let handle = try? FileHandle(forReadingFrom: doc.url) {
            let head = String(decoding: handle.readData(ofLength: 200), as: UTF8.self)
            try? handle.close()
            recipe = RunRecipe.recipe(fileName: name, firstLine: head.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init))
        }
        runRecipes[doc.url] = .some(recipe)
        return recipe
    }

    /// ⌘R: saves the active file and runs it in the terminal's Run tab, from
    /// the file's own folder.
    func runActive() {
        guard let doc = activeDocument, let recipe = runRecipe(for: doc) else { NSSound.beep(); return }
        if doc.isDirty {
            do { try doc.save() } catch { NSAlert(error: error).runModal(); return }
            scheduleStatus()
            agent.refreshAllPending()
        }
        let shell = ProcessInfo.processInfo.environment["SHELL"]
        let file = doc.url.standardizedFileURL
        missingTool = nil
        terminal.run(RunRecipe.inLoginShell(recipe.script(toolchains: Self.toolchains.path), shell: shell), shown: recipe.command,
                     file: file, directory: doc.url.deletingLastPathComponent()) { [weak self] result in
            if let s = result?.status, s == RunRecipe.installable || s == RunRecipe.needsAppleTools {
                self?.missingTool = MissingTool(file: file, recipe: recipe)
            }
        }
    }

    /// A file that could not run because its language is not on the Mac.
    struct MissingTool: Equatable {
        let file: URL
        let recipe: RunRecipe.Recipe
        /// The Run button's label while this is the case.
        var label: String { recipe.isApple ? "Install Apple's Tools" : "Install \(recipe.name)" }
    }

    /// Where Kaimara keeps the languages it installs; shared by every profile.
    /// (`KAIMARA_TOOLCHAINS` points the scripted checks at a scratch folder.)
    static let toolchains = ProcessInfo.processInfo.environment["KAIMARA_TOOLCHAINS"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Kaimara/toolchains")

    /// Installs the language the last run was missing, then runs the file.
    /// Apple's tools come from macOS's own installer, which the user finishes.
    func installMissingTool() {
        guard let missing = missingTool else { return }
        missingTool = nil
        if missing.recipe.isApple {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["--install"]
            try? p.run()
            return
        }
        terminal.run(missing.recipe.installScript(toolchains: Self.toolchains.path),
                     shown: "Installing \(missing.recipe.name) into Kaimara's own folder",
                     file: missing.file, directory: missing.file.deletingLastPathComponent()) { [weak self] result in
            guard let self, result?.status == 0, self.activeDocument?.url.standardizedFileURL == missing.file else { return }
            self.runActive()
        }
    }

    func newTerminal() {
        terminal.newShell()
        if !terminal.visible { withAnimation(Motion.panel) { terminal.visible = true } }
        terminal.focusSoon()
    }

    init(root: URL) {
        self.root = root.standardizedFileURL
        rootNode = FileNode(url: self.root, isDirectory: true)
        rootNode.loadChildren()
        rootNode.isExpanded = true
        git = Git.discoverRoot(from: root).map { Git(root: $0) }
        watcher = FileWatcher(root: self.root) { [weak self] paths, rescan in self?.filesChanged(paths, rescan: rescan) }
        refreshGit()
        // @Published emits before the value changes: read it on the next turn of the run loop.
        agentPendingSub = agent.$pending.receive(on: RunLoop.main).sink { [weak self] _ in self?.pushAgentChanges() }
    }

    /// Gives every open editor the agent's pending hunks for its file.
    func pushAgentChanges() {
        let agent = self.agent
        for doc in documents.values {
            guard let c = doc.controller else { continue }
            c.agentChanges.onKeep = { [weak agent] in agent?.keep($0) }
            c.agentChanges.onRevert = { [weak agent] in agent?.revert($0) }
            c.agentChanges.update(agent.pendingHunks(path: relativePath(doc.url)))
            configureAutocomplete(c, doc)
        }
    }

    /// Suggestions use the agent panel's provider (with a fast model where it
    /// has one). The offline demo only suggests when asked to, its
    /// suggestions being placeholders; the Claude Code CLI is too slow for it.
    private func configureAutocomplete(_ c: EditorController, _ doc: Document) {
        let root = self.root
        let path = relativePath(doc.url)
        let language = doc.kind == .markdown ? "Markdown" : doc.language.displayName
        c.autocomplete.source = { [weak agent] in
            guard let agent else { return nil }
            let cfg = agent.config
            guard let model = cfg.autocompleteModel else { return nil }
            if cfg.kind == .demo && !Autocomplete.demoSuggestions { return nil }
            let secrets = agent.secrets
            return .init(key: "\(cfg.id)|\(cfg.baseURL)|\(model)", model: model,
                         makeProvider: { try cfg.makeProvider(secrets: secrets, workspace: root, readOnly: true) },
                         path: path, language: language)
        }
    }

    var name: String { root.lastPathComponent }

    var activeContent: TabContent? { tabs.first { $0.id == activeTab }?.content }

    var activeDocument: Document? {
        if case .document(let url) = activeContent { return documents[url] }
        return nil
    }

    // MARK: Tabs

    func open(_ url: URL) {
        let url = url.standardizedFileURL
        if documents[url] == nil {
            let d = Document(url: url)
            documents[url] = d
        }
        show(.document(url))
    }

    func show(_ content: TabContent) {
        if let t = tabs.first(where: { $0.content == content }) {
            activeTab = t.id
        } else {
            let t = Tab(content: content)
            if let i = tabs.firstIndex(where: { $0.id == activeTab }) { tabs.insert(t, at: i + 1) } else { tabs.append(t) }
            activeTab = t.id
        }
    }

    func close(_ id: UUID) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[i]
        if case .document(let url) = tab.content, let doc = documents[url], doc.isDirty {
            let alert = NSAlert()
            alert.messageText = "Save changes to \(doc.name)?"
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Don't Save")
            switch alert.runModal() {
            case .alertFirstButtonReturn: try? doc.save()
            case .alertSecondButtonReturn: return
            default: break
            }
        }
        tabs.remove(at: i)
        if case .document(let url) = tab.content { documents[url] = nil }
        if activeTab == id { activeTab = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)].id }
    }

    func closeActive() { if let activeTab { close(activeTab) } }

    func selectTab(offset: Int) {
        guard !tabs.isEmpty, let i = tabs.firstIndex(where: { $0.id == activeTab }) else { return }
        activeTab = tabs[(i + offset + tabs.count) % tabs.count].id
    }

    /// ⌘I: inline edit in the active editor, with the agent panel's provider and model.
    func startInlineEdit() {
        guard let doc = activeDocument, let c = doc.controller else { return }
        let cfg = agent.config
        let secrets = agent.secrets
        let root = self.root
        c.beginInlineEdit(.init(
            providerName: cfg.name, model: cfg.model,
            makeProvider: { try cfg.makeProvider(secrets: secrets, workspace: root, readOnly: true) },
            path: relativePath(doc.url),
            language: doc.kind == .markdown ? "Markdown" : doc.language.displayName))
    }

    func saveActive() {
        guard let doc = activeDocument else { return }
        do { try doc.save() } catch { NSAlert(error: error).runModal() }
        if doc.isLaTeX { Task { await doc.latex.build() } }
        scheduleStatus()
        agent.refreshAllPending()
    }

    func relativePath(_ url: URL) -> String {
        let p = url.standardizedFileURL.path, r = root.path
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : url.lastPathComponent
    }

    // MARK: File events

    private func filesChanged(_ paths: [String], rescan: Bool = false) {
        var dirs = Set<String>()
        var gitChanged = false, refsChanged = false
        var worktreeChanged = false
        for p in paths {
            if p.contains("/.git/") || p.hasSuffix("/.git") {
                gitChanged = true
                if p.contains("/refs/") || p.hasSuffix("/HEAD") || p.contains("packed-refs") { refsChanged = true }
                continue
            }
            worktreeChanged = true
            let url = URL(fileURLWithPath: p)
            // The changed item's folder, and the item itself in case it is a folder.
            dirs.insert(realPath(url.deletingLastPathComponent()))
            dirs.insert(realPath(url))
        }
        if worktreeChanged || rescan {
            rootNode.refresh(changed: rescan ? nil : dirs)
            for doc in documents.values { doc.reloadIfChangedOnDisk() }
            // Keep visible search results current (quietly, after a pause).
            if showSidebar, sidebarMode == .search, !search.query.isEmpty { search.schedule(delay: 600) }
        }
        if refsChanged { refsVersion += 1 }
        if worktreeChanged || gitChanged { scheduleStatus() }
    }

    // MARK: Git

    /// Debounced (~300 ms) status refresh, computed off the main thread.
    func scheduleStatus() {
        pendingStatus = true
        guard statusTask == nil else { return }
        statusTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self else { return }
            while self.pendingStatus {
                self.pendingStatus = false
                await self.refreshGitNow()
            }
            self.statusTask = nil
        }
    }

    func refreshGit() { scheduleStatus() }

    private func refreshGitNow() async {
        guard let git else { return }
        let result: (RepoStatus, [Branch])? = await Task.detached(priority: .utility) {
            guard let s = try? git.status() else { return nil }
            return (s, (try? git.branches()) ?? [])
        }.value
        guard let (s, b) = result else { return }
        if s != status { status = s }
        if b != branches { branches = b }
    }

    /// Runs a git operation off the main thread, then refreshes status.
    func gitAction(_ body: @escaping @Sendable (Git) throws -> Void) {
        guard let git else { return }
        Task {
            let error: String? = await Task.detached(priority: .userInitiated) {
                do { try body(git); return nil } catch { return "\(error)" }
            }.value
            gitError = error
            await refreshGitNow()
            refsVersion += 1
        }
    }

    func badge(for url: URL) -> String? {
        guard git != nil else { return nil }
        let rel = repoRelative(url)
        if let e = status.entries.first(where: { $0.path == rel }) { return e.badge }
        return nil
    }

    func repoRelative(_ url: URL) -> String {
        guard let git else { return relativePath(url) }
        let r = git.root.resolvingSymlinksInPath().path
        let p = url.resolvingSymlinksInPath().path
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : relativePath(url)
    }

    func directoryHasChanges(_ url: URL) -> Bool {
        let rel = repoRelative(url) + "/"
        return status.entries.contains { $0.path.hasPrefix(rel) && $0.kind != .ignored }
    }
}

@MainActor
final class CaretStatus: ObservableObject {
    @Published private(set) var line = 1
    @Published private(set) var column = 1
    func update(line: Int, column: Int) {
        if line != self.line { self.line = line }
        if column != self.column { self.column = column }
    }
}
