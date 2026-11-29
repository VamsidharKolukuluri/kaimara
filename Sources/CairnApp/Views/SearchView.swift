import Agent
import AppKit
import SwiftUI

/// ⇧⌘F: search every file in the project (honouring .gitignore), results
/// grouped by file; a click opens the file at the line.
@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { schedule() } }
    @Published var caseSensitive = false { didSet { schedule() } }
    @Published var regex = false { didSet { schedule() } }
    @Published private(set) var groups: [(path: String, hits: [Workspace.SearchHit])] = []
    @Published private(set) var total = 0
    @Published private(set) var searching = false
    @Published private(set) var error: String?
    @Published var focusRequest = 0
    let limit = 2_000
    private let root: URL
    private var task: Task<Void, Never>?

    init(root: URL) { self.root = root }

    func schedule() {
        task?.cancel()
        let q = query, cs = caseSensitive, re = regex, root = root, limit = limit
        guard !q.isEmpty else { groups = []; total = 0; error = nil; searching = false; return }
        searching = true
        task = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            let result: Result<[Workspace.SearchHit], Error> = await Task.detached(priority: .userInitiated) {
                Result { try Workspace(root: root).search(q, regex: re, caseSensitive: cs, limit: limit) }
            }.value
            guard !Task.isCancelled else { return }
            searching = false
            switch result {
            case .success(let hits):
                error = nil
                var order: [String] = []
                var by: [String: [Workspace.SearchHit]] = [:]
                for h in hits { if by[h.path] == nil { order.append(h.path) }; by[h.path, default: []].append(h) }
                groups = order.map { ($0, by[$0]!) }
                total = hits.count
            case .failure(let e):
                error = regex ? "Invalid regular expression." : "\(e)"
                groups = []; total = 0
            }
        }
    }
}

struct SearchView: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var model: SearchModel
    @EnvironmentObject var theme: ThemeStore
    @FocusState private var focused: Bool
    @State private var collapsed: Set<String> = []

    var body: some View {
        let p = theme.palette
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium)).foregroundStyle(p.dim)
                    TextField("", text: $model.query, prompt: Text("Search in \(ws.name)").foregroundStyle(p.dim.opacity(0.8)))
                        .textFieldStyle(.plain).font(.system(size: 13)).focused($focused)
                    if model.searching { ProgressView().controlSize(.mini) }
                }
                .padding(.horizontal, 10).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(focused ? 0.07 : 0.045)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? p.tint.opacity(0.45) : .clear, lineWidth: 1))
                QuietToggleChip(title: "Aa", symbol: "textformat", isOn: $model.caseSensitive).help("Match case")
                QuietToggleChip(title: ".*", symbol: "chevron.left.forwardslash.chevron.right", isOn: $model.regex).help("Regular expression")
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            HStack {
                Text(summary).font(.system(size: 11.5)).foregroundStyle(model.error == nil ? p.dim : Color(nsColor: p.lane(4)))
                Spacer()
                if !model.groups.isEmpty {
                    QuietButton(title: collapsed.isEmpty ? "Collapse All" : "Expand All") {
                        collapsed = collapsed.isEmpty ? Set(model.groups.map(\.path)) : []
                    }
                }
            }
            .padding(.horizontal, 16).frame(height: 26)
            Rectangle().fill(p.hairline).frame(height: 1)
            if model.query.isEmpty {
                EmptyState(icon: "magnifyingglass", text: "Search every file in the project. Ignored files are skipped.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.groups, id: \.path) { g in
                            fileHeader(g.path, count: g.hits.count)
                            if !collapsed.contains(g.path) {
                                ForEach(Array(g.hits.enumerated()), id: \.offset) { _, h in hitRow(h) }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .onAppear { focused = true }
        .onChange(of: model.focusRequest) { focused = true }
    }

    private var summary: String {
        if let e = model.error { return e }
        if model.query.isEmpty { return " " }
        if model.searching && model.total == 0 { return "Searching…" }
        let files = model.groups.count
        let more = model.total >= model.limit ? " (first \(model.limit))" : ""
        return model.total == 0 ? "No results" : "\(model.total) result\(model.total == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s")\(more)"
    }

    private func fileHeader(_ path: String, count: Int) -> some View {
        let p = theme.palette
        let open = !collapsed.contains(path)
        return HStack(spacing: 6) {
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(p.dim)
                .rotationEffect(.degrees(open ? 90 : 0))
            Text((path as NSString).lastPathComponent).font(.system(size: 12.5, weight: .medium)).foregroundStyle(p.fg)
            Text((path as NSString).deletingLastPathComponent).font(.system(size: 11.5)).foregroundStyle(p.dim).lineLimit(1)
            Spacer()
            Text("\(count)").font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.dim)
                .padding(.horizontal, 6).padding(.vertical, 1).background(Capsule().fill(p.fg.opacity(0.07)))
        }
        .padding(.horizontal, 14).frame(height: 26)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(Motion.quick) { if open { collapsed.insert(path) } else { collapsed.remove(path) } } }
    }

    private func hitRow(_ h: Workspace.SearchHit) -> some View {
        SearchHitRow(hit: h, query: model.query, caseSensitive: model.caseSensitive, regex: model.regex) {
            ws.open(ws.root.appendingPathComponent(h.path))
            DispatchQueue.main.async { ws.activeDocument?.controller?.goTo(line: h.line) }
        }
    }
}

private struct SearchHitRow: View {
    let hit: Workspace.SearchHit
    let query: String
    let caseSensitive: Bool
    let regex: Bool
    let open: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(hit.line)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(p.dim)
                .frame(width: 40, alignment: .trailing)
            Text(highlighted).font(.system(size: 12, design: .monospaced)).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 18).padding(.trailing, 14).frame(height: 22)
        .background(Rectangle().fill(p.fg.opacity(hover ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: open)
    }

    /// The line with leading space trimmed and the match picked out.
    private var highlighted: AttributedString {
        let p = theme.palette
        let line = hit.text.trimmingCharacters(in: .whitespaces)
        var a = AttributedString(line)
        a.foregroundColor = p.fg.opacity(0.85)
        let ns = line as NSString
        var r = NSRange(location: NSNotFound, length: 0)
        if regex, let re = try? NSRegularExpression(pattern: query, options: caseSensitive ? [] : [.caseInsensitive]) {
            r = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length))?.range ?? r
        } else {
            r = ns.range(of: query, options: caseSensitive ? [] : [.caseInsensitive])
        }
        if r.location != NSNotFound, r.length > 0, let range = Range(r, in: line),
           let lo = AttributedString.Index(range.lowerBound, within: a), let hi = AttributedString.Index(range.upperBound, within: a) {
            a[lo..<hi].backgroundColor = p.tint.opacity(0.22)
            a[lo..<hi].foregroundColor = p.fg
        }
        return a
    }
}
