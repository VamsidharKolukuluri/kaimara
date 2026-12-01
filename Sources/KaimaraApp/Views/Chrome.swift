import SwiftUI

// MARK: Sidebar

/// The left panel: the file tree or Search, switched at the top (beside the
/// window buttons). Both keep their state while the other is shown.
struct Sidebar: View {
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                QuietSegments(options: [
                    .init(WorkspaceModel.SidebarMode.files, symbol: "doc.on.doc", help: "Files  ⇧⌘1"),
                    .init(.search, symbol: "magnifyingglass", help: "Search  ⇧⌘F"),
                ], selection: $ws.sidebarMode)
            }
            .padding(.trailing, 8).frame(height: 38)
            ZStack {
                FileTreeView(ws: ws).opacity(ws.sidebarMode == .files ? 1 : 0)
                    .allowsHitTesting(ws.sidebarMode == .files)
                if ws.sidebarMode == .search {
                    SearchSidebar(ws: ws, model: ws.search).transition(.opacity)
                }
            }
        }
        .animation(Motion.quick, value: ws.sidebarMode)
    }
}

// MARK: File tree

struct FileTreeView: View {
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                Text(ws.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.palette.dim)
                    .lineLimit(1)
                Spacer()
                QuietButton(symbol: "plus", help: "New File  ⌘N") { ws.beginNewItem(folder: false, in: ws.root) }
                QuietButton(symbol: "folder.badge.plus", help: "New Folder  ⌥⌘N") { ws.beginNewItem(folder: true, in: ws.root) }
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.top, 2).padding(.bottom, 4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let n = ws.naming, !isRename(n), realPath(n.parent) == realPath(ws.root) {
                        NamingRow(ws: ws, naming: n, depth: 0)
                    }
                    RootRows(node: ws.rootNode, ws: ws)
                }
                .padding(.horizontal, 8).padding(.bottom, 12)
            }
            .contextMenu {
                Button("New File") { ws.beginNewItem(folder: false, in: ws.root) }
                Button("New Folder") { ws.beginNewItem(folder: true, in: ws.root) }
                Divider()
                Button("Reveal in Finder") { ws.revealInFinder(ws.root) }
            }
        }
    }
}

/// The top level of the tree. It observes the root node itself, so files
/// created in the root folder from outside (the agent, a terminal) appear.
private struct RootRows: View {
    @ObservedObject var node: FileNode
    @ObservedObject var ws: WorkspaceModel

    var body: some View {
        ForEach(node.children ?? []) { child in
            FileRow(node: child, ws: ws, depth: 0)
        }
    }
}

private func isRename(_ n: WorkspaceModel.Naming) -> Bool {
    if case .rename = n.kind { return true }
    return false
}

/// The name being typed in the tree: for a new file or folder (its own row,
/// at the top of the folder), or a rename (in place of the name).
struct NamingRow: View {
    @ObservedObject var ws: WorkspaceModel
    let naming: WorkspaceModel.Naming
    let depth: Int
    @EnvironmentObject var theme: ThemeStore
    @State private var text = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 10, weight: .medium)).foregroundStyle(p.tint).frame(width: 10)
                TextField("", text: $text, prompt: Text(prompt).foregroundStyle(p.dim.opacity(0.7)))
                    .textFieldStyle(.plain).font(.system(size: 12.5)).foregroundStyle(p.fg)
                    .focused($focused)
                    .onSubmit { error = ws.commitNaming(text); if error != nil { focused = true } }
                    .onExitCommand { ws.cancelNaming() }
                    .onChange(of: text) { error = nil }
                    .onChange(of: focused) { if !focused && ws.naming == naming { ws.cancelNaming() } }
            }
            .padding(.leading, CGFloat(depth) * 12 + 4).padding(.trailing, 6).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke((error == nil ? p.tint : Color(nsColor: p.lane(4))).opacity(0.5), lineWidth: 1))
            if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(Color(nsColor: p.lane(4)))
                    .padding(.leading, CGFloat(depth) * 12 + 19).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if case .rename(let u) = naming.kind { text = u.lastPathComponent }
            DispatchQueue.main.async {
                focused = true
                // Select the name without its extension, as Finder does.
                if case .rename(let u) = naming.kind, let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                    let stem = (u.lastPathComponent as NSString).deletingPathExtension
                    editor.setSelectedRange(NSRange(location: 0, length: (stem as NSString).length))
                }
            }
        }
    }

    private var icon: String {
        switch naming.kind {
        case .newFile: "doc"
        case .newFolder: "folder"
        case .rename: "pencil"
        }
    }

    private var prompt: String {
        switch naming.kind {
        case .newFile: "File name (a/b.swift makes folders)"
        case .newFolder: "Folder name"
        case .rename: "New name"
        }
    }
}

struct FileRow: View {
    @ObservedObject var node: FileNode
    @ObservedObject var ws: WorkspaceModel
    let depth: Int
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let active = ws.activeContent == .document(node.url.standardizedFileURL)
        let renaming: Bool = { if case .rename(let u)? = ws.naming?.kind { return realPath(u) == realPath(node.url) }; return false }()
        VStack(alignment: .leading, spacing: 0) {
            if renaming, let n = ws.naming {
                NamingRow(ws: ws, naming: n, depth: depth)
            } else {
            HStack(spacing: 5) {
                Image(systemName: node.isDirectory ? "chevron.right" : "")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                    .frame(width: 10)
                    .foregroundStyle(p.dim)
                Text(node.name)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                    .foregroundStyle(active ? p.tint : p.fg.opacity(node.name.hasPrefix(".") ? 0.55 : 0.9))
                Spacer(minLength: 4)
                if node.isDirectory {
                    if ws.directoryHasChanges(node.url) {
                        Circle().fill(p.tint.opacity(0.6)).frame(width: 4, height: 4)
                    }
                } else if let b = ws.badge(for: node.url) {
                    Text(b).font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(badgeColor(b))
                }
            }
            .padding(.leading, CGFloat(depth) * 12 + 4).padding(.trailing, 6).padding(.vertical, 3.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(active ? p.tint.opacity(0.12) : (hover ? p.fg.opacity(0.05) : .clear)))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture {
                if node.isDirectory {
                    if node.children == nil { node.loadChildren() }
                    withAnimation(Motion.quick) { node.isExpanded.toggle() }
                } else {
                    ws.open(node.url)
                }
            }
            .contextMenu { menu }
            }
            if node.isDirectory && node.isExpanded {
                if let n = ws.naming, !isRename(n), realPath(n.parent) == realPath(node.url) {
                    NamingRow(ws: ws, naming: n, depth: depth + 1)
                }
                ForEach(node.children ?? []) { child in
                    FileRow(node: child, ws: ws, depth: depth + 1)
                }
            }
        }
    }

    @ViewBuilder private var menu: some View {
        let folder = node.isDirectory ? node.url : node.url.deletingLastPathComponent()
        Button("New File") { ws.beginNewItem(folder: false, in: folder) }
        Button("New Folder") { ws.beginNewItem(folder: true, in: folder) }
        Divider()
        Button("Rename…") { ws.beginRename(node.url) }
        Button("Move to Trash") { ws.trash(node.url) }
        Divider()
        Button("Reveal in Finder") { ws.revealInFinder(node.url) }
        Button("Copy Path") { ws.copyPath(node.url, relative: false) }
        Button("Copy Relative Path") { ws.copyPath(node.url, relative: true) }
    }

    private func badgeColor(_ b: String) -> Color {
        let p = theme.palette
        switch b {
        case "A", "?": return Color(nsColor: p.lane(3))
        case "D": return Color(nsColor: p.lane(4))
        case "U": return Color(nsColor: p.lane(1))
        default: return p.dim
        }
    }
}

// MARK: Tabs

struct TabBar: View {
    @ObservedObject var ws: WorkspaceModel
    let leadingInset: CGFloat
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        HStack(spacing: 2) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(ws.tabs) { tab in
                        TabItem(tab: tab, ws: ws)
                    }
                }
                .padding(.leading, leadingInset)
            }
            Spacer(minLength: 0)
            RunButton(ws: ws, terminal: ws.terminal)
            TraceButton(ws: ws, trace: ws.trace).padding(.trailing, 4)
            ExportButton(ws: ws).padding(.trailing, 4)
            PanelToggle(icon: "arrow.triangle.branch", active: ws.rightPanel == .git, help: "Source Control  ⇧⌘G") {
                withAnimation(Motion.panel) { ws.rightPanel = ws.rightPanel == .git ? nil : .git }
            }
            PanelToggle(icon: "ladybug", active: ws.rightPanel == .debug, help: "Debug  ⇧⌘D") {
                withAnimation(Motion.panel) { ws.rightPanel = ws.rightPanel == .debug ? nil : .debug }
            }
            PanelToggle(icon: "sparkle", active: ws.rightPanel == .agent, help: "Agent  ⇧⌘A") {
                withAnimation(Motion.panel) { ws.rightPanel = ws.rightPanel == .agent ? nil : .agent }
            }
            .padding(.trailing, 8)
        }
        .frame(height: 38)
        .animation(Motion.quick, value: ws.tabs)
    }
}

struct TabItem: View {
    let tab: Tab
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let active = ws.activeTab == tab.id
        let dirty: Bool = { if case .document(let u) = tab.content { return ws.documents[u]?.isDirty ?? false }; return false }()
        HStack(spacing: 6) {
            Text(tab.content.title).font(.system(size: 12)).lineLimit(1)
                .foregroundStyle(active ? p.fg : p.dim)
            ZStack {
                if hover {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(p.dim)
                        .onTapGesture { ws.close(tab.id) }
                } else if dirty {
                    Circle().fill(p.tint).frame(width: 6, height: 6)
                }
            }
            .frame(width: 12, height: 12)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(active ? p.fg.opacity(0.07) : (hover ? p.fg.opacity(0.035) : .clear))
        )
        .overlay(alignment: .bottom) {
            if active { Capsule().fill(p.tint).frame(height: 2).padding(.horizontal, 10).offset(y: 4) }
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { withAnimation(Motion.quick) { ws.activeTab = tab.id } }
        .transition(.opacity)
    }
}

struct PanelToggle: View {
    let icon: String
    let active: Bool
    let help: String
    let action: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12))
                .foregroundStyle(active ? theme.palette.tint : theme.palette.dim)
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(hover ? theme.palette.fg.opacity(0.06) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

// MARK: Status bar

struct StatusBar: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var focus = FocusTimerModel.shared
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        HStack(spacing: 14) {
            if ws.git != nil {
                Label(ws.status.branch.head ?? String(ws.status.branch.oid?.prefix(7) ?? "detached"), systemImage: "arrow.triangle.branch")
                let n = ws.status.entries.count
                if n > 0 { Text("\(n) changed") }
            }
            Spacer()
            UpdateChip()
            if let doc = ws.activeDocument, doc.kind == .code || doc.kind == .markdown {
                CaretLabel(caret: ws.caret)
                Text(doc.kind == .markdown ? "Markdown" : doc.language.displayName)
            }
            if focus.showTimer { FocusChip().padding(.horizontal, -6) }
            if focus.showClock { ClockLabel() }
        }
        .labelStyle(.titleAndIcon)
        .font(.system(size: 11))
        .foregroundStyle(p.dim.opacity(0.85))
        .padding(.horizontal, 14)
        .frame(height: 24)
    }
}

struct CaretLabel: View {
    @ObservedObject var caret: CaretStatus
    var body: some View { Text("Ln \(caret.line), Col \(caret.column)").monospacedDigit() }
}
