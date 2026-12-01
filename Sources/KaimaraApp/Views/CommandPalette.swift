import Agent
import EditorCore
import SwiftUI
import Themes

/// One thing the palette can do.
struct PaletteItem: Identifiable {
    enum Kind { case file, command, theme, recent, line }
    let id: String
    let kind: Kind
    let title: String
    var detail: String = ""
    var shortcut: String = ""
    var themeID: String?
    let run: @MainActor () -> Void
}

/// ⌘K: files, commands, themes, recent folders and go-to-line in one fuzzy list.
/// Prefixes: `>` commands only, `:` go to line, `theme` themes.
struct CommandPalette: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var theme: ThemeStore
    @State private var query = ""
    @State private var selection = 0
    @State private var files: [String] = []
    @FocusState private var focused: Bool

    var body: some View {
        let p = theme.palette
        let results = self.results
        ZStack(alignment: .top) {
            Color.black.opacity(0.12).ignoresSafeArea().onTapGesture(perform: dismiss)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(p.dim)
                    TextField(placeholder, text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .focused($focused)
                        .onSubmit { run(results) }
                }
                .padding(.horizontal, 16).padding(.vertical, 13)
                if !results.isEmpty {
                    Rectangle().fill(p.hairline).frame(height: 1)
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 1) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { i, item in
                                    PaletteRow(item: item, selected: i == selection)
                                        .id(i)
                                        .onTapGesture { selection = i; run(results) }
                                }
                            }
                            .padding(6)
                        }
                        .frame(maxHeight: 360)
                        .onChange(of: selection) { proxy.scrollTo(selection) }
                    }
                }
            }
            .frame(width: 580)
            .background(RoundedRectangle(cornerRadius: 12).fill(p.panelBG).shadow(color: .black.opacity(0.18), radius: 24, y: 8))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.hairline))
            .padding(.top, 72)
        }
        .onAppear {
            focused = true
            query = app.paletteMode == .commands ? ">" : app.paletteMode == .goToLine ? ":" : app.paletteMode == .themes ? "theme " : ""
            loadFiles()
        }
        .onChange(of: query) { selection = 0; previewSelected() }
        .onChange(of: selection) { previewSelected() }
        .onKeyPress(.downArrow) { selection = min(selection + 1, max(0, results.count - 1)); return .handled }
        .onKeyPress(.upArrow) { selection = max(selection - 1, 0); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
    }

    private var placeholder: String {
        app.workspace == nil ? "Open a recent folder, or type > for commands" : "Open a file, > for commands, : for a line"
    }

    private func loadFiles() {
        guard let ws = app.workspace else { return }
        let root = ws.root
        Task {
            files = await Task.detached(priority: .userInitiated) { (try? Workspace(root: root).listFiles(limit: 50_000)) ?? [] }.value
        }
    }

    // MARK: Results

    private var results: [PaletteItem] {
        let q = query
        if q.hasPrefix(":") {
            let n = Int(q.dropFirst().trimmingCharacters(in: .whitespaces))
            guard let n, let c = app.workspace?.activeDocument?.controller else { return [] }
            return [PaletteItem(id: "line", kind: .line, title: "Go to line \(n)", run: { c.goTo(line: n) })]
        }
        if q.lowercased().hasPrefix("theme") {
            let rest = String(q.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            return FuzzyMatch.rank(rest, themeItems, limit: 40) { $0.title }.map(\.0)
        }
        if q.hasPrefix(">") {
            return FuzzyMatch.rank(String(q.dropFirst()), commands, limit: 60) { $0.title }.map(\.0)
        }
        var pool: [PaletteItem] = []
        if app.paletteMode != .files { pool += commands }
        pool += recentItems
        let fileItems = FuzzyMatch.rank(q, files, limit: 60) { $0 }.map { path, _ in
            PaletteItem(id: "f:" + path, kind: .file, title: (path as NSString).lastPathComponent,
                        detail: (path as NSString).deletingLastPathComponent) { [weak ws = app.workspace] in
                guard let ws else { return }
                ws.open(ws.root.appendingPathComponent(path))
            }
        }
        if q.isEmpty { return Array((fileItems.prefix(8) + pool).prefix(60)) }
        let ranked = FuzzyMatch.rank(q, pool, limit: 20) { $0.title }
        // Files first when the query looks like a file; otherwise interleave by score.
        let cmds = ranked.filter { $0.1.score > 6 }.map(\.0)
        return Array((q.contains(".") || q.contains("/") ? fileItems + cmds : cmds.prefix(4) + fileItems + cmds.dropFirst(4)).prefix(60))
    }

    private var recentItems: [PaletteItem] {
        app.recentFolders.map { url in
            PaletteItem(id: "r:" + url.path, kind: .recent, title: "Open Recent: " + url.lastPathComponent,
                        detail: (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath) { app.open(folder: url) }
        }
    }

    private var themeItems: [PaletteItem] {
        ThemeLibrary.bundled.map { t in
            PaletteItem(id: "t:" + t.id, kind: .theme, title: "Theme: " + t.name,
                        detail: (t.appearance == .dark ? "Dark" : "Light") + (t.credit.map { " · " + $0 } ?? ""),
                        themeID: t.id) { theme.choose(t) }
        }
    }

    private var commands: [PaletteItem] {
        var c: [PaletteItem] = [
            .init(id: "c:open", kind: .command, title: "Open Folder…", shortcut: "⌘O") { app.chooseFolder() },
            .init(id: "c:theme", kind: .command, title: "Change Theme…") { query = "theme " },
            .init(id: "c:glow", kind: .command, title: theme.glow ? "Turn Neon Glow Off" : "Turn Neon Glow On",
                  detail: "Synthwave '84 only") { theme.glow.toggle() },
            .init(id: "c:caret", kind: .command, title: "Caret: Smooth / Classic / Solid",
                  detail: "now " + app.caretStyleRaw) {
                let order = ["smooth", "classic", "solid"]
                app.caretStyleRaw = order[((order.firstIndex(of: app.caretStyleRaw) ?? 0) + 1) % order.count]
            },
            .init(id: "c:settings", kind: .command, title: "Settings…", shortcut: "⌘,") {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            },
        ]
        guard let ws = app.workspace else { return c }
        c += [
            .init(id: "c:save", kind: .command, title: "Save", shortcut: "⌘S") { ws.saveActive() },
            .init(id: "c:close", kind: .command, title: "Close Tab", shortcut: "⌘W") { ws.closeActive() },
            .init(id: "c:line", kind: .command, title: "Go to Line…", shortcut: "⌃G") { query = ":" },
            .init(id: "c:find", kind: .command, title: "Find in File", shortcut: "⌘F") {
                DispatchQueue.main.async { ws.showFind() }
            },
            .init(id: "c:files", kind: .command, title: "Toggle Files", shortcut: "⌘B") { withAnimation(Motion.panel) { ws.showSidebar.toggle() } },
            .init(id: "c:git", kind: .command, title: "Source Control", shortcut: "⇧⌘G") { withAnimation(Motion.panel) { ws.rightPanel = ws.rightPanel == .git ? nil : .git } },
            .init(id: "c:agent", kind: .command, title: "Agent", shortcut: "⇧⌘A") { withAnimation(Motion.panel) { ws.rightPanel = ws.rightPanel == .agent ? nil : .agent } },
            .init(id: "c:history", kind: .command, title: "Git History", shortcut: "⇧⌘H") { ws.show(.history) },
            .init(id: "c:newconv", kind: .command, title: "Agent: New Conversation") { ws.agent.newConversation() },
            .init(id: "c:review", kind: .command, title: "Review Agent Changes", shortcut: "⇧⌘R") { ws.show(.agentChanges) },
            .init(id: "c:search", kind: .command, title: "Search in Project", shortcut: "⇧⌘F") {
                DispatchQueue.main.async { ws.showSearch() }
            },
            .init(id: "c:findreplace", kind: .command, title: "Find and Replace in File", shortcut: "⌥⌘F") {
                DispatchQueue.main.async { ws.showFind(replace: true) }
            },
            .init(id: "c:replace", kind: .command, title: "Replace in Project", shortcut: "⌥⇧⌘F") {
                DispatchQueue.main.async { ws.search.showReplace = true; ws.showSearch() }
            },
            .init(id: "c:focus", kind: .command, title: "Focus Timer: Start or Pause", detail: "Pomodoro") {
                FocusTimerModel.shared.showTimer = true; FocusTimerModel.shared.toggle()
            },
            .init(id: "c:focusreset", kind: .command, title: "Focus Timer: Reset") { FocusTimerModel.shared.resetAll() },
            .init(id: "c:focusskip", kind: .command, title: "Focus Timer: Skip to Next Phase") { FocusTimerModel.shared.skip() },
            .init(id: "c:focusshow", kind: .command, title: "Toggle Focus Timer in Status Bar") { FocusTimerModel.shared.showTimer.toggle() },
            .init(id: "c:clock", kind: .command, title: "Toggle Clock in Status Bar") { FocusTimerModel.shared.showClock.toggle() },
            .init(id: "c:showfiles", kind: .command, title: "Show Files", shortcut: "⇧⌘1") {
                withAnimation(Motion.panel) { ws.showSidebar = true; ws.sidebarMode = .files }
            },
            .init(id: "c:addselection", kind: .command, title: "Add Selection to Chat", detail: "As an @-mention", shortcut: "⌘L") {
                DispatchQueue.main.async { ws.agent.addSelectionToChat() }
            },
            .init(id: "c:mode", kind: .command, title: "Agent Mode: \(ws.agent.mode == .agent ? "Plan" : "Agent")",
                  detail: "Agent edits; Plan only reads and proposes") {
                ws.agent.mode = ws.agent.mode == .agent ? .plan : .agent
            },
            .init(id: "c:exportpdf", kind: .command, title: "Export as PDF…", detail: "Markdown or LaTeX", shortcut: "⇧⌘E") {
                DispatchQueue.main.async { ws.exportActive(.pdf) }
            },
            .init(id: "c:exporthtml", kind: .command, title: "Export as HTML…", detail: "Markdown") {
                DispatchQueue.main.async { ws.exportActive(.html) }
            },
            .init(id: "c:newfile", kind: .command, title: "New File", detail: "In the current file's folder", shortcut: "⌘N") {
                DispatchQueue.main.async { ws.beginNewItem(folder: false) }
            },
            .init(id: "c:newfolder", kind: .command, title: "New Folder", shortcut: "⌥⌘N") {
                DispatchQueue.main.async { ws.beginNewItem(folder: true) }
            },
            .init(id: "c:autocomplete", kind: .command,
                  title: Autocomplete.isEnabled ? "Turn Autocomplete Off" : "Turn Autocomplete On",
                  detail: "Ghost-text suggestions; Tab accepts") {
                Autocomplete.isEnabled.toggle()
                if !Autocomplete.isEnabled { ws.activeDocument?.controller?.autocomplete.dismiss() }
            },
            .init(id: "c:autocompletedemo", kind: .command,
                  title: UserDefaults.standard.bool(forKey: "autocomplete.demo") ? "Hide Demo Suggestions" : "Show Demo Suggestions",
                  detail: "Placeholder suggestions from the offline demo provider") {
                UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "autocomplete.demo"), forKey: "autocomplete.demo")
            },
            .init(id: "c:run", kind: .command, title: "Run File", shortcut: "⌘R") {
                DispatchQueue.main.async { ws.runActive() }
            },
            .init(id: "c:comment", kind: .command, title: "Toggle Comment", shortcut: "⌘/") {
                DispatchQueue.main.async { ws.activeDocument?.controller?.textView.toggleComment() }
            },
            .init(id: "c:moveup", kind: .command, title: "Move Line Up", shortcut: "⌥↑") {
                DispatchQueue.main.async { ws.activeDocument?.controller?.textView.moveLines(up: true) }
            },
            .init(id: "c:movedown", kind: .command, title: "Move Line Down", shortcut: "⌥↓") {
                DispatchQueue.main.async { ws.activeDocument?.controller?.textView.moveLines(up: false) }
            },
            .init(id: "c:duplicate", kind: .command, title: "Duplicate Line", shortcut: "⇧⌥↓") {
                DispatchQueue.main.async { ws.activeDocument?.controller?.textView.duplicateLines() }
            },
            .init(id: "c:trace", kind: .command, title: "Trace File", detail: "Record the run and step through it, forwards and backwards", shortcut: "⇧⌘T") {
                DispatchQueue.main.async { ws.debug.mode = .trace; withAnimation(Motion.panel) { ws.rightPanel = .debug }; ws.trace.start() }
            },
            .init(id: "c:debug", kind: .command, title: "Debug File", shortcut: "F5") {
                DispatchQueue.main.async { ws.debug.startOrContinue() }
            },
            .init(id: "c:breakpoint", kind: .command, title: "Toggle Breakpoint", shortcut: "F9") {
                DispatchQueue.main.async { ws.debug.toggleBreakpointAtCaret() }
            },
            .init(id: "c:terminal", kind: .command, title: "Toggle Terminal", shortcut: "⌃`") {
                DispatchQueue.main.async { ws.toggleTerminal() }
            },
            .init(id: "c:newterminal", kind: .command, title: "New Terminal", shortcut: "⌃⇧`") {
                DispatchQueue.main.async { ws.newTerminal() }
            },
            .init(id: "c:inline", kind: .command, title: "Edit Selection with Agent", shortcut: "⌘I") {
                DispatchQueue.main.async { ws.startInlineEdit() }
            },
            .init(id: "c:closefolder", kind: .command, title: "Close Folder") { app.closeFolder() },
        ]
        if ws.activeDocument?.kind == .markdown {
            for m in WorkspaceModel.MarkdownMode.allCases {
                c.append(.init(id: "c:md" + m.rawValue, kind: .command, title: "Markdown: " + m.rawValue.capitalized) { ws.markdownMode = m })
            }
        }
        for b in ws.branches where !b.isCurrent {
            c.append(.init(id: "c:br" + b.name, kind: .command, title: "Switch Branch: " + b.name) { ws.gitAction { try $0.switchBranch(b.name) } })
        }
        for cfg in ws.agent.providers {
            c.append(.init(id: "c:prov" + cfg.id, kind: .command, title: "Agent Provider: " + cfg.name) { ws.agent.selectedID = cfg.id })
        }
        return c
    }

    // MARK: Actions

    private func previewSelected() {
        let r = results
        guard selection < r.count, let id = r[selection].themeID else {
            if theme.previewID != nil { theme.previewID = nil }
            return
        }
        theme.previewID = id
    }

    private func run(_ results: [PaletteItem]) {
        guard selection < results.count else { return }
        let item = results[selection]
        // Commands that rewrite the query keep the palette open.
        let keepsOpen = item.id == "c:theme" || item.id == "c:line"
        if !keepsOpen { theme.previewID = nil; app.showPalette = false }
        item.run()
    }

    private func dismiss() {
        theme.previewID = nil
        app.showPalette = false
    }
}

struct PaletteRow: View {
    let item: PaletteItem
    let selected: Bool
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 11)).foregroundStyle(p.dim).frame(width: 16)
            Text(item.title).font(.system(size: 13)).lineLimit(1)
            Text(item.detail).font(.system(size: 11.5)).foregroundStyle(p.dim).lineLimit(1).truncationMode(.head)
            Spacer(minLength: 8)
            if !item.shortcut.isEmpty { Text(item.shortcut).font(.system(size: 11)).foregroundStyle(p.dim) }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? p.tint.opacity(0.16) : (hover ? p.fg.opacity(0.04) : .clear)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }

    private var icon: String {
        switch item.kind {
        case .file: "doc"
        case .command: "command"
        case .theme: "paintpalette"
        case .recent: "clock"
        case .line: "arrow.right.to.line"
        }
    }
}
