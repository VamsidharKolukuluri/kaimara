import Agent
import GitKit
import SwiftUI

/// A quiet strip above a file the agent changed: how many changes are waiting,
/// next / previous, and Keep All / Revert All for this file.
struct AgentChangesStrip: View {
    @ObservedObject var agent: AgentModel
    @ObservedObject var doc: Document
    let path: String
    let controller: EditorController
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        let hunks = agent.pendingHunks(path: path)
        if !hunks.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkle").font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.tint)
                    Text(doc.isDirty ? "Agent changes are hidden while this file has unsaved edits"
                                     : "The agent changed this file · \(hunks.count) \(hunks.count == 1 ? "change" : "changes") to review")
                        .foregroundStyle(p.dim).lineLimit(1)
                    Spacer(minLength: 8)
                    if !doc.isDirty {
                        StripIcon(icon: "chevron.up", help: "Previous change") { controller.agentChanges.reveal(next: false) }
                        StripIcon(icon: "chevron.down", help: "Next change") { controller.agentChanges.reveal(next: true) }
                    }
                    HunkButton(title: "Revert All") { agent.revertFile(path) }
                    HunkButton(title: "Keep All") { agent.keepFile(path) }
                }
                .font(.system(size: 11.5))
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(p.tint.opacity(0.05))
                Rectangle().fill(p.hairline).frame(height: 1)
            }
            .transition(.opacity)
        }
    }
}

struct StripIcon: View {
    let icon: String
    let help: String
    let action: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold))
                .frame(width: 22, height: 20)
                .background(RoundedRectangle(cornerRadius: 5).fill(theme.palette.fg.opacity(hover ? 0.07 : 0)))
                .foregroundStyle(theme.palette.dim)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

/// Every change the agent made that is still waiting for review, across files.
struct AgentReviewTab: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var agent: AgentModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        let files = agent.pendingFiles
        if files.isEmpty {
            EmptyState(icon: "checkmark.circle", text: "No agent changes waiting for review.")
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack {
                        let n = files.reduce(0) { $0 + max(1, $1.file.hunks.count) }
                        Text("\(n) \(n == 1 ? "change" : "changes") in \(Set(files.map(\.file.path)).count) \(files.count == 1 ? "file" : "files")")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                        HunkButton(title: "Revert All") { agent.revertAll() }
                        HunkButton(title: "Keep All") { agent.keepAll() }
                    }
                    ForEach(files, id: \.file.path) { entry in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Button { ws.open(ws.root.appendingPathComponent(entry.file.path)) } label: {
                                    Text(entry.file.path).font(.system(size: 13, weight: .medium)).underline(false)
                                }
                                .buttonStyle(.plain)
                                .help("Open in the editor")
                                let a = entry.file.hunks.reduce(0) { $0 + $1.addedCount }, r = entry.file.hunks.reduce(0) { $0 + $1.removedCount }
                                Text("+\(a)").foregroundStyle(Color(nsColor: p.lane(3))).font(.system(size: 11.5).monospacedDigit())
                                Text("−\(r)").foregroundStyle(Color(nsColor: p.lane(4))).font(.system(size: 11.5).monospacedDigit())
                                if entry.file.isNewFile { Text("new file").font(.system(size: 11)).foregroundStyle(p.dim) }
                                Spacer()
                                HunkButton(title: "Revert File") { agent.revertFile(entry.file.path) }
                                HunkButton(title: "Keep File") { agent.keepFile(entry.file.path) }
                            }
                            DiffContent(diff: entry.file, showsPath: false) { hunk in
                                HStack(spacing: 8) {
                                    if let item = agent.pendingHunks(path: entry.file.path).first(where: { $0.hunk.id == hunk.id }) {
                                        HunkButton(title: "Revert") { agent.revert(item) }
                                        HunkButton(title: "Keep") { agent.keep(item) }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .animation(Motion.quick, value: files.map(\.file.hunks.count))
        }
    }
}
