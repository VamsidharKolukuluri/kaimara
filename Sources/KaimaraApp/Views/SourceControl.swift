import GitKit
import SwiftUI

struct SourceControlPanel: View {
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore
    @State private var message = ""
    @State private var newBranch = ""
    @State private var creatingBranch = false

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: "Source Control") {
                Button { ws.show(.history) } label: { Image(systemName: "clock.arrow.circlepath") }
                    .buttonStyle(.plain).foregroundStyle(p.dim).help("History  ⇧⌘H")
            }
            if ws.git == nil {
                EmptyState(icon: "arrow.triangle.branch", text: "This folder isn't a git repository.")
            } else {
                branchPicker.padding(.horizontal, 16).padding(.bottom, 10)
                commitBox.padding(.horizontal, 16).padding(.bottom, 12)
                if let e = ws.gitError {
                    Text(e).font(.system(size: 11)).foregroundStyle(Color(nsColor: p.lane(4)))
                        .padding(.horizontal, 16).padding(.bottom, 8).textSelection(.enabled)
                }
                Rectangle().fill(p.hairline).frame(height: 1)
                if ws.status.entries.isEmpty {
                    EmptyState(icon: "checkmark.circle", text: "No changes. The tree is clean.")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            let staged = ws.status.staged
                            let unstaged = ws.status.unstaged
                            if !staged.isEmpty {
                                section("Staged", count: staged.count, action: "Unstage All") {
                                    ws.gitAction { try $0.unstage(paths: staged.map(\.path)) }
                                }
                                ForEach(staged, id: \.path) { e in ChangeRow(ws: ws, entry: e, staged: true) }
                            }
                            if !unstaged.isEmpty {
                                section("Changes", count: unstaged.count, action: "Stage All") {
                                    ws.gitAction { try $0.stage(paths: unstaged.map(\.path)) }
                                }
                                ForEach(unstaged, id: \.path) { e in ChangeRow(ws: ws, entry: e, staged: false) }
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 8)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var branchPicker: some View {
        HStack {
            Menu {
                ForEach(ws.branches) { b in
                    Button { ws.gitAction { try $0.switchBranch(b.name) } } label: {
                        if b.isCurrent { Label(b.name, systemImage: "checkmark") } else { Text(b.name) }
                    }
                }
                Divider()
                Button("New Branch…") { creatingBranch = true }
            } label: {
                Label(ws.status.branch.head ?? "detached HEAD", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Spacer()
            if ws.status.branch.ahead > 0 || ws.status.branch.behind > 0 {
                Text("↑\(ws.status.branch.ahead) ↓\(ws.status.branch.behind)").font(.system(size: 11)).foregroundStyle(theme.palette.dim)
            }
        }
        .popover(isPresented: $creatingBranch) {
            HStack {
                TextField("branch-name", text: $newBranch).frame(width: 180)
                    .onSubmit(createBranch)
                Button("Create", action: createBranch).disabled(newBranch.isEmpty)
            }
            .padding(12)
        }
    }

    private func createBranch() {
        let name = newBranch.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        ws.gitAction { try $0.createBranch(name) }
        newBranch = ""
        creatingBranch = false
    }

    private var commitBox: some View {
        let p = theme.palette
        return VStack(alignment: .trailing, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if message.isEmpty {
                    Text("Commit message").foregroundStyle(p.dim.opacity(0.7)).padding(.top, 6).padding(.leading, 9)
                }
                TextEditor(text: $message)
                    .scrollContentBackground(.hidden)
                    .padding(4)
            }
            .font(.system(size: 12.5))
            .frame(height: 64)
            .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.hairline))
            Button("Commit") {
                let m = message
                ws.gitAction { try $0.commit(message: m) }
                message = ""
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || ws.status.staged.isEmpty)
        }
    }

    private func section(_ title: String, count: Int, action: String, perform: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.palette.dim)
            Text("\(count)").font(.system(size: 11)).foregroundStyle(theme.palette.dim.opacity(0.7))
            Spacer()
            Button(action, action: perform).buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(theme.palette.tint)
        }
        .padding(.horizontal, 8).padding(.top, 8).padding(.bottom, 4)
    }
}

struct ChangeRow: View {
    @ObservedObject var ws: WorkspaceModel
    let entry: StatusEntry
    let staged: Bool
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let selected = ws.activeContent == .diff(path: entry.path, staged: staged)
        HStack(spacing: 6) {
            Text((entry.path as NSString).lastPathComponent).font(.system(size: 12.5)).lineLimit(1)
            Text((entry.path as NSString).deletingLastPathComponent).font(.system(size: 11)).foregroundStyle(p.dim)
                .lineLimit(1).truncationMode(.head)
            Spacer(minLength: 4)
            if hover {
                Button { ws.gitAction { [path = entry.path, staged] git in
                    if staged { try git.unstage(paths: [path]) } else { try git.stage(paths: [path]) }
                } } label: { Image(systemName: staged ? "minus" : "plus").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(p.tint).help(staged ? "Unstage" : "Stage")
            }
            Text(staged ? String(entry.indexCode) : entry.badge).font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(p.dim)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 5).fill(selected ? p.tint.opacity(0.12) : (hover ? p.fg.opacity(0.05) : .clear)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { ws.show(.diff(path: entry.path, staged: staged)) }
    }
}

struct PanelHeader<Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: Accessory
    @EnvironmentObject var theme: ThemeStore
    var body: some View {
        HStack {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.palette.dim)
            Spacer()
            accessory
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 12)
        .frame(height: 38)
    }
}

struct EmptyState: View {
    let icon: String
    let text: String
    @EnvironmentObject var theme: ThemeStore
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 20, weight: .light))
            Text(text).font(.system(size: 12)).multilineTextAlignment(.center)
        }
        .foregroundStyle(theme.palette.dim.opacity(0.8))
        .frame(maxWidth: .infinity).padding(.vertical, 40).padding(.horizontal, 24)
    }
}

// MARK: Diff tabs

/// Working-tree or staged diff of one file, with per-hunk stage/unstage/discard.
struct DiffTab: View {
    @ObservedObject var ws: WorkspaceModel
    let path: String
    let staged: Bool
    @State private var diff: FileDiff?
    @State private var loaded = false

    var body: some View {
        Group {
            if let diff {
                DiffView(diff: diff) { hunk in
                    HStack(spacing: 10) {
                        if staged {
                            HunkButton(title: "Unstage") { ws.gitAction { try $0.unstage(hunk: hunk, of: diff) } }
                        } else if !diff.isNewFile || isTracked {
                            HunkButton(title: "Discard") { confirmDiscard(hunk, diff) }
                            HunkButton(title: "Stage") { ws.gitAction { try $0.stage(hunk: hunk, of: diff) } }
                        } else {
                            HunkButton(title: "Stage File") { ws.gitAction { [path] in try $0.stage(paths: [path]) } }
                        }
                    }
                }
            } else if loaded {
                EmptyState(icon: "checkmark.circle", text: "No \(staged ? "staged" : "unstaged") changes in \(path).")
            }
        }
        .task(id: ws.status) { await load() }
    }

    private var isTracked: Bool {
        ws.status.entries.first { $0.path == path }?.kind != .untracked
    }

    private func load() async {
        guard let git = ws.git else { return }
        let untracked = !staged && ws.status.entries.first { $0.path == path }?.kind == .untracked
        let p = path, s = staged
        diff = await Task.detached { try? git.diff(path: p, staged: s, untracked: untracked) }.value
        loaded = true
    }

    private func confirmDiscard(_ hunk: Hunk, _ diff: FileDiff) {
        let alert = NSAlert()
        alert.messageText = "Discard this change?"
        alert.informativeText = "The hunk is removed from the working tree. Use ⌘Z in an open editor or the agent's checkpoints to get it back."
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            ws.gitAction { try $0.discard(hunk: hunk, of: diff) }
        }
    }
}

struct CommitDiffTab: View {
    @ObservedObject var ws: WorkspaceModel
    let oid: String
    let path: String
    @State private var diff: FileDiff?

    var body: some View {
        Group {
            if let diff { DiffView(diff: diff) { _ in EmptyView() } } else { Color.clear }
        }
        .task {
            guard let git = ws.git else { return }
            let o = oid, p = path
            diff = await Task.detached {
                let parent = (try? git.commitDetails(o))?.parents.first
                return try? git.commitDiff(o, parent: parent, path: p)
            }.value
        }
    }
}

struct HunkButton: View {
    let title: String
    let action: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .medium))
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(theme.palette.tint.opacity(hover ? 0.2 : 0.1)))
        }
        .buttonStyle(.plain)
        .foregroundStyle(theme.palette.tint)
        .onHover { hover = $0 }
    }
}

/// Unified diff, hunk by hunk, with soft add/remove washes.
struct DiffView<Actions: View>: View {
    let diff: FileDiff
    @ViewBuilder var actions: (Hunk) -> Actions

    var body: some View {
        ScrollView {
            DiffContent(diff: diff, actions: actions).padding(20)
        }
    }
}

/// A file's hunks as rows, with per-hunk actions; no scroll view of its own.
struct DiffContent<Actions: View>: View {
    let diff: FileDiff
    var showsPath = true
    @ViewBuilder var actions: (Hunk) -> Actions
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
            LazyVStack(alignment: .leading, spacing: 14) {
                if showsPath { Text(diff.path).font(.system(size: 13, weight: .medium)).padding(.bottom, 2) }
                if diff.isBinary { Text("Binary file changed.").foregroundStyle(p.dim) }
                ForEach(diff.hunks) { hunk in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(hunk.header).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.dim).lineLimit(1)
                            Spacer()
                            actions(hunk)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                            DiffLineRow(line: line)
                        }
                    }
                    .padding(.bottom, 4)
                    .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.025)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.hairline))
                }
            }
    }
}

struct DiffLineRow: View {
    let line: DiffLine
    @EnvironmentObject var theme: ThemeStore
    var body: some View {
        let p = theme.palette
        let (sign, bg): (String, Color) = switch line.kind {
        case .added: ("+", Color(nsColor: p.diffAdded))
        case .removed: ("−", Color(nsColor: p.diffRemoved))
        case .context: (" ", .clear)
        case .noNewline: ("\\", .clear)
        }
        HStack(alignment: .top, spacing: 0) {
            Text(line.oldLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(p.dim.opacity(0.6))
            Text(line.newLine.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(p.dim.opacity(0.6))
            Text(sign).frame(width: 20).foregroundStyle(p.dim)
            Text(line.kind == .noNewline ? "No newline at end of file" : line.text)
                .foregroundStyle(line.kind == .noNewline ? p.dim : p.fg)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.vertical, 1.5)
        .background(bg)
        .textSelection(.enabled)
    }
}
