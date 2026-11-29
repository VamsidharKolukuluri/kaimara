import GitKit
import SwiftUI

/// Pages commits from `git log --topo-order` and lays out lanes incrementally,
/// so loading page N never changes rows already shown.
@MainActor
final class HistoryModel: ObservableObject {
    @Published private(set) var rows: [GraphRow] = []
    @Published private(set) var searchResults: [GraphCommit]?
    @Published var query = HistoryQuery() { didSet { reload() } }
    @Published var search = "" { didSet { runSearch() } }
    @Published private(set) var details: Git.CommitDetails?
    @Published var selection: String? { didSet { loadDetails() } }
    @Published private(set) var lastPageMillis: Double = 0
    private(set) var exhausted = false
    private var loading = false
    private var layout = GraphLayout()
    private var generation = 0
    let git: Git
    static let pageSize = 400

    init(git: Git) { self.git = git }

    func reload() {
        generation += 1
        layout = GraphLayout()
        rows = []
        exhausted = false
        loading = false
        loadMore()
    }

    func loadMore() {
        guard !loading, !exhausted else { return }
        loading = true
        let gen = generation, skip = layout.rows.count, q = query, git = git
        Task {
            let start = CFAbsoluteTimeGetCurrent()
            let commits = await Task.detached(priority: .userInitiated) { (try? git.history(q, skip: skip, limit: Self.pageSize)) ?? [] }.value
            guard gen == generation else { return }
            var l = layout
            let added = await Task.detached { () -> (GraphLayout, [GraphRow]) in
                let new = Array(l.append(commits))
                return (l, new)
            }.value
            guard gen == generation else { return }
            layout = added.0
            rows.append(contentsOf: added.1)
            lastPageMillis = (CFAbsoluteTimeGetCurrent() - start) * 1000
            exhausted = commits.count < Self.pageSize
            loading = false
            if ProcessInfo.processInfo.environment["CAIRN_LATENCY"] == "1" {
                FileHandle.standardError.write(Data(String(format: "history: page of %d commits (skip %d) in %.0f ms\n", commits.count, skip, lastPageMillis).utf8))
            }
        }
    }

    private func runSearch() {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { searchResults = nil; return }
        let git = git
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard text == search.trimmingCharacters(in: .whitespaces) else { return }
            let found = await Task.detached { (try? git.searchHistory(text)) ?? [] }.value
            if text == search.trimmingCharacters(in: .whitespaces) { searchResults = found }
        }
    }

    private func loadDetails() {
        guard let oid = selection else { details = nil; return }
        let git = git
        Task {
            let d = await Task.detached { try? git.commitDetails(oid) }.value
            if selection == oid { details = d }
        }
    }
}

struct HistoryView: View {
    @ObservedObject var ws: WorkspaceModel
    @StateObject private var model: HistoryModel
    @EnvironmentObject var theme: ThemeStore

    init(ws: WorkspaceModel) {
        self.ws = ws
        _model = StateObject(wrappedValue: HistoryModel(git: ws.git ?? Git(root: ws.root)))
    }

    var body: some View {
        let p = theme.palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                QuietSegments(options: [(true, "All branches"), (false, "Current branch")], selection: $model.query.allBranches)
                QuietToggleChip(title: "Checkpoints", symbol: "square.stack.3d.up", isOn: $model.query.showCheckpoints)
                    .help("Show Cairn's agent checkpoints (refs/cairn/*)")
                Spacer()
                QuietSearchField(prompt: "Search message, author, hash", text: $model.search)
                    .frame(width: 240)
            }
            .padding(.horizontal, 14).frame(height: 40)
            Rectangle().fill(p.hairline).frame(height: 1)
            if ws.git == nil {
                EmptyState(icon: "clock", text: "Not a git repository.")
            } else if let results = model.searchResults {
                List(results, selection: $model.selection) { c in
                    CommitText(commit: c).tag(c.oid).contextMenu { menu(for: c) }
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
            } else {
                List(selection: $model.selection) {
                    ForEach(Array(model.rows.enumerated()), id: \.element.commit.oid) { i, row in
                        GraphRowView(row: row, isHead: row.commit.refs.contains { $0.kind == .head })
                            .tag(row.commit.oid)
                            .listRowInsets(EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6))
                            .contextMenu { menu(for: row.commit) }
                            .onAppear { if i >= model.rows.count - 60 { model.loadMore() } }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, GraphRowView.height)
            }
            if let d = model.details {
                Rectangle().fill(p.hairline).frame(height: 1)
                CommitDetailsView(details: d, ws: ws).frame(height: 190)
            }
        }
        .onAppear { if model.rows.isEmpty { model.reload() } }
        .onChange(of: ws.refsVersion) { model.reload() }
    }

    @ViewBuilder
    private func menu(for c: GraphCommit) -> some View {
        Button("Copy Hash") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c.oid, forType: .string)
        }
        Button("Create Branch Here…") {
            let alert = NSAlert()
            alert.messageText = "New branch at \(c.shortOid)"
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
            alert.accessoryView = field
            alert.addButton(withTitle: "Create")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            if alert.runModal() == .alertFirstButtonReturn {
                let name = field.stringValue.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { ws.gitAction { try $0.createBranch(name, at: c.oid) } }
            }
        }
        Button("Check Out (detached)") {
            if !ws.status.entries.filter({ $0.kind != .untracked }).isEmpty {
                let alert = NSAlert()
                alert.messageText = "You have uncommitted changes."
                alert.informativeText = "Git will carry them over if it can, or refuse. Check out \(c.shortOid) anyway?"
                alert.addButton(withTitle: "Check Out")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            ws.gitAction { try $0.checkoutDetached(c.oid) }
        }
    }
}

/// One commit row: lanes drawn with Canvas, then labels and quiet columns.
struct GraphRowView: View {
    let row: GraphRow
    let isHead: Bool
    static let height: CGFloat = 26
    static let laneWidth: CGFloat = 14
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        let width = CGFloat(max(row.width, 1)) * Self.laneWidth + 6
        HStack(spacing: 8) {
            Canvas { ctx, size in draw(ctx, size, p) }
                .frame(width: min(width, 220), height: Self.height)
            CommitText(commit: row.commit)
        }
        .frame(height: Self.height)
    }

    private func x(_ lane: Int) -> CGFloat { CGFloat(lane) * Self.laneWidth + Self.laneWidth / 2 + 2 }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize, _ p: Palette) {
        let h = size.height, mid = h / 2
        let lw: CGFloat = 1.4
        func color(_ c: Int) -> Color { Color(nsColor: p.lane(c)) }
        for e in row.passThrough {
            var path = Path(); path.move(to: CGPoint(x: x(e.lane), y: 0)); path.addLine(to: CGPoint(x: x(e.lane), y: h))
            ctx.stroke(path, with: .color(color(e.color)), lineWidth: lw)
        }
        let dot = CGPoint(x: x(row.lane), y: mid)
        for e in row.incoming {
            var path = Path(); path.move(to: CGPoint(x: x(e.lane), y: 0))
            if e.lane == row.lane { path.addLine(to: dot) } else {
                path.addCurve(to: dot, control1: CGPoint(x: x(e.lane), y: mid * 0.9), control2: CGPoint(x: dot.x, y: mid * 0.2))
            }
            ctx.stroke(path, with: .color(color(e.color)), lineWidth: lw)
        }
        for e in row.outgoing {
            var path = Path(); path.move(to: dot)
            let end = CGPoint(x: x(e.lane), y: h)
            if e.lane == row.lane { path.addLine(to: end) } else {
                path.addCurve(to: end, control1: CGPoint(x: dot.x, y: mid + mid * 0.8), control2: CGPoint(x: end.x, y: mid + mid * 0.1))
            }
            ctx.stroke(path, with: .color(color(e.color)), lineWidth: lw)
        }
        let r: CGFloat = row.commit.isMerge ? 3 : 4
        let rect = CGRect(x: dot.x - r, y: dot.y - r, width: r * 2, height: r * 2)
        ctx.fill(Path(ellipseIn: rect), with: .color(color(row.color)))
        if isHead {
            ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -2.5, dy: -2.5)), with: .color(color(row.color)), lineWidth: 1.2)
        } else if row.commit.isMerge {
            ctx.fill(Path(ellipseIn: rect.insetBy(dx: 1.4, dy: 1.4)), with: .color(Color(nsColor: p.background)))
        }
    }
}

struct CommitText: View {
    let commit: GraphCommit
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        HStack(spacing: 6) {
            ForEach(commit.refs.filter { $0.kind != .head }, id: \.self) { ref in
                Text(ref.name.replacingOccurrences(of: "refs/cairn/checkpoints/", with: "checkpoint "))
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 6).padding(.vertical, 1.5)
                    .background(Capsule().fill(pillColor(ref).opacity(0.16)))
                    .foregroundStyle(pillColor(ref))
                    .lineLimit(1)
            }
            Text(commit.subject).font(.system(size: 12.5)).lineLimit(1)
            Spacer(minLength: 8)
            Text(commit.author).font(.system(size: 11.5)).foregroundStyle(p.dim).lineLimit(1).frame(width: 120, alignment: .leading)
            Text(Self.relative.localizedString(for: commit.date, relativeTo: Date())).font(.system(size: 11.5)).foregroundStyle(p.dim)
                .lineLimit(1).frame(width: 90, alignment: .leading)
            Text(commit.shortOid).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.dim.opacity(0.8)).frame(width: 58, alignment: .leading)
        }
    }

    static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .abbreviated; return f
    }()

    private func pillColor(_ ref: RefLabel) -> Color {
        let p = theme.palette
        switch ref.kind {
        case .branch, .head: return p.tint
        case .remote: return Color(nsColor: p.lane(5))
        case .tag: return Color(nsColor: p.lane(1))
        case .checkpoint: return p.dim
        }
    }
}

struct CommitDetailsView: View {
    let details: Git.CommitDetails
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        HStack(alignment: .top, spacing: 18) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(details.message).font(.system(size: 12.5)).textSelection(.enabled)
                    Text("\(details.author) <\(details.authorEmail)>").font(.system(size: 11)).foregroundStyle(p.dim)
                    Text(details.date.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 11)).foregroundStyle(p.dim)
                    Text("\(details.oid)\nparents: \(details.parents.map { String($0.prefix(7)) }.joined(separator: ", "))")
                        .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(p.dim).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(details.files, id: \.path) { f in
                        HStack(spacing: 6) {
                            Text(f.status.rawValue).font(.system(size: 10.5, weight: .medium, design: .rounded)).foregroundStyle(p.dim).frame(width: 12)
                            Text(f.path).font(.system(size: 12)).lineLimit(1).truncationMode(.head)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .onTapGesture { ws.show(.commitDiff(oid: details.oid, path: f.path)) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 300)
        }
        .padding(14)
    }
}

// MARK: Quiet controls

/// A segmented choice drawn like the rest of Cairn: plain words on a faint
/// track, the chosen one lifted on a soft pill that glides between options.
struct QuietSegments<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value
    @EnvironmentObject var theme: ThemeStore
    @Namespace private var pill
    @State private var hover: Value?

    var body: some View {
        let p = theme.palette
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                let on = value == selection
                Text(title)
                    .font(.system(size: 11.5, weight: on ? .medium : .regular))
                    .foregroundStyle(on ? p.fg : (hover == value ? p.fg.opacity(0.8) : p.dim))
                    .padding(.horizontal, 10).frame(height: 22)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(nsColor: p.background))
                                .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.hairline.opacity(0.8), lineWidth: 0.5))
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(Motion.quick) { selection = value } }
                    .onHover { hover = $0 ? value : (hover == value ? nil : hover) }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.05)))
        .fixedSize()
    }
}

/// An on/off chip: an icon and a word, tinted when on.
struct QuietToggleChip: View {
    let title: String
    let symbol: String
    @Binding var isOn: Bool
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .medium))
            Text(title).font(.system(size: 11.5, weight: isOn ? .medium : .regular))
        }
        .foregroundStyle(isOn ? p.tint : (hover ? p.fg.opacity(0.8) : p.dim))
        .padding(.horizontal, 10).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 8).fill(isOn ? p.tint.opacity(0.13) : p.fg.opacity(hover ? 0.06 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(isOn ? p.tint.opacity(0.25) : p.hairline, lineWidth: 0.5))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(Motion.quick) { isOn.toggle() } }
        .onHover { hover = $0 }
        .animation(Motion.quick, value: hover)
        .fixedSize()
    }
}

/// A borderless search field on a faint fill, with a clear button.
struct QuietSearchField: View {
    let prompt: String
    @Binding var text: String
    @EnvironmentObject var theme: ThemeStore
    @FocusState private var focused: Bool

    var body: some View {
        let p = theme.palette
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.dim)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(p.dim.opacity(0.8)))
                .textFieldStyle(.plain).font(.system(size: 11.5)).foregroundStyle(p.fg)
                .focused($focused)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)).foregroundStyle(p.dim)
                }
                .buttonStyle(.plain).help("Clear")
            }
        }
        .padding(.horizontal, 9).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(focused ? 0.07 : 0.045)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? p.tint.opacity(0.45) : .clear, lineWidth: 1))
        .animation(Motion.quick, value: focused)
    }
}
