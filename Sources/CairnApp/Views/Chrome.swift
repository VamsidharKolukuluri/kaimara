import SwiftUI

// MARK: File tree

struct FileTreeView: View {
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(ws.name).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.palette.dim)
                Spacer()
            }
            .padding(.leading, 16).padding(.top, 40).padding(.bottom, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(ws.rootNode.children ?? []) { node in
                        FileRow(node: node, ws: ws, depth: 0)
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 12)
            }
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
        VStack(alignment: .leading, spacing: 0) {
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
            if node.isDirectory && node.isExpanded {
                ForEach(node.children ?? []) { child in
                    FileRow(node: child, ws: ws, depth: depth + 1)
                }
            }
        }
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
            PanelToggle(icon: "arrow.triangle.branch", active: ws.rightPanel == .git, help: "Source Control  ⇧⌘G") {
                withAnimation(Motion.panel) { ws.rightPanel = ws.rightPanel == .git ? nil : .git }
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
            if let doc = ws.activeDocument, doc.kind == .code || doc.kind == .markdown {
                CaretLabel(caret: ws.caret)
                Text(doc.kind == .markdown ? "Markdown" : doc.language.displayName)
            }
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
