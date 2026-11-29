import Agent
import AppKit
import SwiftUI

/// Search in the sidebar (⇧⌘F), like VS Code's: every file that contains the
/// text, each with its matching lines; match case, whole word, regex, files
/// to include and exclude, and replace (one match, one file, or all).
@MainActor
final class SearchModel: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { schedule() } } }
    @Published var replacement = ""
    @Published var caseSensitive = false { didSet { schedule() } }
    @Published var wholeWord = false { didSet { schedule() } }
    @Published var regex = false { didSet { schedule() } }
    @Published var include = "" { didSet { if include != oldValue { schedule() } } }
    @Published var exclude = "" { didSet { if exclude != oldValue { schedule() } } }
    @Published var showReplace = false
    @Published var showFilters = false
    @Published private(set) var groups: [Group] = []
    @Published private(set) var total = 0
    @Published private(set) var searching = false
    @Published private(set) var error: String?
    @Published var focusRequest = 0
    /// The search the results came from (for replacing and highlighting).
    private(set) var search: ProjectSearch?
    let limit = 5_000
    private let root: URL
    private var task: Task<Void, Never>?
    /// Text of files open in an editor (saved or not), by relative path.
    var unsaved: () -> [String: String] = { [:] }

    struct Group: Identifiable, Equatable {
        let path: String
        var hits: [ProjectSearch.Hit]
        var id: String { path }
        var matchCount: Int { hits.reduce(0) { $0 + max(1, $1.matches.count) } }
    }

    init(root: URL) { self.root = root }

    var options: ProjectSearch.Options {
        .init(query: query, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: regex, include: include, exclude: exclude)
    }

    func schedule(delay: Int = 180) {
        task?.cancel()
        let opts = options, root = root, limit = limit, unsaved = unsaved()
        guard !opts.query.isEmpty else { groups = []; total = 0; error = nil; searching = false; search = nil; return }
        searching = true
        task = Task {
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled else { return }
            let result: Result<(ProjectSearch, [ProjectSearch.Hit]), Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    let s = try ProjectSearch(opts)
                    return (s, try s.run(in: Workspace(root: root), limit: limit, overrides: unsaved))
                }
            }.value
            guard !Task.isCancelled else { return }
            searching = false
            switch result {
            case .success(let (s, hits)):
                error = nil
                search = s
                var order: [String] = []
                var by: [String: [ProjectSearch.Hit]] = [:]
                for h in hits { if by[h.path] == nil { order.append(h.path) }; by[h.path, default: []].append(h) }
                groups = order.map { Group(path: $0, hits: by[$0]!) }
                total = groups.reduce(0) { $0 + $1.matchCount }
            case .failure(let e):
                error = (e as? WorkspaceError)?.description == "invalid regular expression" ? "Invalid regular expression." : "\(e)"
                groups = []; total = 0; search = nil
            }
        }
    }

    /// Hides one file's results (until the next search).
    func dismiss(_ path: String) {
        groups.removeAll { $0.path == path }
        total = groups.reduce(0) { $0 + $1.matchCount }
    }

    var fileCount: Int { groups.count }
}

// MARK: Replacing

extension WorkspaceModel {
    /// Replaces matches from the search results: in an open file through the
    /// editor (one undo step, left unsaved), otherwise on disk. `line` and
    /// `match` narrow it to one line or one match. Returns the count replaced.
    @discardableResult
    func replaceSearchResults(path: String, line: Int? = nil, match: Int? = nil) -> Int {
        guard let s = search.search else { return 0 }
        let url = root.appendingPathComponent(path).standardizedFileURL
        let with = search.replacement
        if let c = documents[url]?.controller {
            let edits = s.edits(in: c.text, with: with, line: line, match: match)
            guard !edits.isEmpty else { return 0 }
            let tv = c.textView
            tv.undoManager?.beginUndoGrouping()
            for e in edits.sorted(by: { $0.range.location > $1.range.location }) where tv.shouldChangeText(in: e.range, replacementString: e.text) {
                tv.textStorage?.replaceCharacters(in: e.range, with: e.text)
                tv.didChangeText()
            }
            tv.undoManager?.endUndoGrouping()
            tv.undoManager?.setActionName("Replace")
            return edits.count
        }
        guard let data = try? Data(contentsOf: url) else { return 0 }
        let text = String(decoding: data, as: UTF8.self)
        let edits = s.edits(in: text, with: with, line: line, match: match)
        guard !edits.isEmpty else { return 0 }
        do {
            try Data(ProjectSearch.apply(edits, to: text).utf8).write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal(); return 0
        }
        return edits.count
    }

    /// Replace All, after a confirmation that says how much will change.
    func replaceAllSearchResults(confirm: Bool = true) {
        let groups = search.groups
        guard !groups.isEmpty else { return }
        if confirm {
            let alert = NSAlert()
            let n = search.total, f = groups.count
            alert.messageText = "Replace \(n) occurrence\(n == 1 ? "" : "s") in \(f) file\(f == 1 ? "" : "s")?"
            alert.informativeText = search.replacement.isEmpty ? "The matches will be deleted." :
                "With “\(search.replacement)”. Open files can be undone with ⌘Z; the others are saved now."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        for g in groups { replaceSearchResults(path: g.path) }
        search.schedule(delay: 0)
        scheduleStatus()
    }

    /// Opens a result and selects the match.
    func openSearchHit(_ h: ProjectSearch.Hit, match: Int = 0) {
        let url = root.appendingPathComponent(h.path)
        open(url)
        let range = h.matches.indices.contains(match) ? h.matches[match] : nil
        let target = url.standardizedFileURL
        Task { [weak self] in
            // A file opened just now gets its editor when its tab first draws.
            for _ in 0..<40 {
                if let c = self?.documents[target]?.controller, c.textView.window != nil { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            await Task.yield()
            guard let c = self?.documents[target]?.controller else { return }
            c.goTo(line: h.line, select: range)
        }
    }
}

extension ProjectSearch.Hit {
    var rowID: String { "\(path):\(line)" }
}

// MARK: Views

struct SearchSidebar: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var model: SearchModel
    @EnvironmentObject var theme: ThemeStore
    @FocusState private var focus: Field?
    @State private var collapsed: Set<String> = []

    enum Field { case query, replace, include, exclude }

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 4) {
                    QuietButton(symbol: model.showReplace ? "chevron.down" : "chevron.right", help: "Toggle Replace") {
                        withAnimation(Motion.quick) { model.showReplace.toggle() }
                        if model.showReplace { focus = .replace }
                    }
                    .frame(width: 18)
                    VStack(spacing: 6) {
                        field(.query, "Search", text: $model.query) {
                            SmallToggle(label: "Aa", help: "Match Case", isOn: $model.caseSensitive)
                            SmallToggle(label: "ab", underline: true, help: "Match Whole Word", isOn: $model.wholeWord)
                            SmallToggle(label: ".*", help: "Use Regular Expression", isOn: $model.regex)
                        }
                        if model.showReplace {
                            HStack(spacing: 4) {
                                field(.replace, "Replace", text: $model.replacement) { EmptyView() }
                                QuietButton(symbol: "text.badge.checkmark", help: "Replace All  ⌥⌘↩") { ws.replaceAllSearchResults() }
                                    .disabled(model.groups.isEmpty)
                                    .opacity(model.groups.isEmpty ? 0.4 : 1)
                            }
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }
                if model.showFilters {
                    VStack(alignment: .leading, spacing: 3) {
                        caption("files to include")
                        field(.include, "e.g. src/**, *.md", text: $model.include) { EmptyView() }
                        caption("files to exclude")
                        field(.exclude, "e.g. *.min.js, build", text: $model.exclude) { EmptyView() }
                    }
                    .padding(.leading, 22)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 6)

            HStack(spacing: 6) {
                Text(summary).font(.system(size: 11)).foregroundStyle(model.error == nil ? p.dim : Color(nsColor: p.lane(4)))
                    .lineLimit(1)
                if model.searching { ProgressView().controlSize(.mini).scaleEffect(0.8) }
                Spacer()
                QuietButton(symbol: "ellipsis", help: "Files to include and exclude") {
                    withAnimation(Motion.quick) { model.showFilters.toggle() }
                }
                .foregroundStyle(!model.include.isEmpty || !model.exclude.isEmpty ? theme.palette.tint : theme.palette.dim)
                if !model.groups.isEmpty {
                    QuietButton(symbol: "arrow.clockwise", help: "Refresh") { model.schedule(delay: 0) }
                    QuietButton(symbol: collapsed.isEmpty ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                                help: collapsed.isEmpty ? "Collapse All" : "Expand All") {
                        withAnimation(Motion.quick) { collapsed = collapsed.isEmpty ? Set(model.groups.map(\.path)) : [] }
                    }
                }
            }
            .padding(.leading, 16).padding(.trailing, 8).frame(height: 24)

            if model.query.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 22, weight: .light))
                    Text("Find text in every file of \(ws.name). Ignored files are skipped.")
                        .font(.system(size: 11.5)).multilineTextAlignment(.center)
                }
                .foregroundStyle(p.dim)
                .padding(24)
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.groups) { g in
                            SearchFileRow(ws: ws, model: model, group: g, open: !collapsed.contains(g.path)) {
                                withAnimation(Motion.quick) {
                                    if collapsed.contains(g.path) { collapsed.remove(g.path) } else { collapsed.insert(g.path) }
                                }
                            }
                            if !collapsed.contains(g.path) {
                                // Ids unique across files: rows of every file share one lazy stack.
                                ForEach(g.hits, id: \.rowID) { h in
                                    SearchHitRow(ws: ws, model: model, hit: h)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 6).padding(.bottom, 12)
                }
            }
        }
        .onAppear { focus = .query }
        .onChange(of: model.focusRequest) { focus = .query }
        .background {
            // ⌥⌘↩: Replace All while the panel is up.
            Button("") { if model.showReplace { ws.replaceAllSearchResults() } }
                .keyboardShortcut(.return, modifiers: [.command, .option]).hidden()
        }
    }

    private func caption(_ s: String) -> some View {
        Text(s).font(.system(size: 10.5)).foregroundStyle(theme.palette.dim)
    }

    private func field<Trailing: View>(_ f: Field, _ prompt: String, text: Binding<String>,
                                       @ViewBuilder trailing: () -> Trailing) -> some View {
        let p = theme.palette
        let on = focus == f
        return HStack(spacing: 2) {
            TextField("", text: text, prompt: Text(prompt).foregroundStyle(p.dim.opacity(0.75)))
                .textFieldStyle(.plain).font(.system(size: 12.5)).focused($focus, equals: f)
                .onSubmit { if f == .replace, model.showReplace { } else { model.schedule(delay: 0) } }
            trailing()
        }
        .padding(.leading, 8).padding(.trailing, 3).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(on ? 0.075 : 0.05)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? p.tint.opacity(0.45) : .clear, lineWidth: 1))
    }

    private var summary: String {
        if let e = model.error { return e }
        if model.query.isEmpty { return " " }
        if model.searching && model.total == 0 { return "Searching…" }
        let f = model.fileCount, n = model.total
        if n == 0 { return "No results" }
        let more = model.groups.reduce(0) { $0 + $1.hits.count } >= model.limit ? "+" : ""
        return "\(n)\(more) result\(n == 1 ? "" : "s") in \(f) file\(f == 1 ? "" : "s")"
    }
}

/// A tiny on/off chip inside a field (Aa, ab, .*).
private struct SmallToggle: View {
    let label: String
    var underline = false
    let help: String
    @Binding var isOn: Bool
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        Button { isOn.toggle() } label: {
            Text(label).font(.system(size: 10.5, weight: .semibold, design: .monospaced)).underline(underline)
                .foregroundStyle(isOn ? p.tint : (hover ? p.fg : p.dim))
                .frame(width: 20, height: 18)
                .background(RoundedRectangle(cornerRadius: 4).fill(isOn ? p.tint.opacity(0.16) : p.fg.opacity(hover ? 0.07 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .animation(Motion.quick, value: isOn)
    }
}

private struct SearchFileRow: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var model: SearchModel
    let group: SearchModel.Group
    let open: Bool
    let toggle: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let path = group.path
        HStack(spacing: 5) {
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(p.dim)
                .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
            Text((path as NSString).lastPathComponent).font(.system(size: 12.5, weight: .medium)).foregroundStyle(p.fg)
                .lineLimit(1).layoutPriority(1)
            Text((path as NSString).deletingLastPathComponent).font(.system(size: 11)).foregroundStyle(p.dim)
                .lineLimit(1).truncationMode(.head)
            Spacer(minLength: 2)
            if hover {
                if model.showReplace {
                    QuietButton(symbol: "text.badge.checkmark", help: "Replace in this file") {
                        ws.replaceSearchResults(path: path); model.schedule(delay: 0)
                    }
                }
                QuietButton(symbol: "xmark", help: "Dismiss") { model.dismiss(path) }
            } else {
                Text("\(group.matchCount)").font(.system(size: 10, weight: .medium)).foregroundStyle(p.dim)
                    .padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(p.fg.opacity(0.08)))
            }
        }
        .padding(.horizontal, 6).frame(height: 24)
        .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(hover ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: toggle)
        .contextMenu {
            Button("Open") { ws.open(ws.root.appendingPathComponent(path)) }
            Button("Reveal in Finder") { ws.revealInFinder(ws.root.appendingPathComponent(path)) }
            Button("Copy Path") { ws.copyPath(ws.root.appendingPathComponent(path), relative: true) }
            Divider()
            Button("Dismiss") { model.dismiss(path) }
        }
    }
}

private struct SearchHitRow: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var model: SearchModel
    let hit: ProjectSearch.Hit
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 4) {
            Text(preview).font(.system(size: 12)).lineLimit(1)
            Spacer(minLength: 0)
            if hover && model.showReplace {
                QuietButton(symbol: "text.badge.checkmark", help: "Replace") {
                    ws.replaceSearchResults(path: hit.path, line: hit.line, match: 0); model.schedule(delay: 0)
                }
            }
        }
        .padding(.leading, 30).padding(.trailing, 6).frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(hover ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { ws.openSearchHit(hit) }
        .help("Line \(hit.line)")
    }

    /// The line around its first match, matches picked out; with Replace
    /// open, the match struck through and its replacement shown after it.
    private var preview: AttributedString {
        let p = theme.palette
        let ns = hit.text as NSString
        let first = hit.matches.first ?? NSRange(location: 0, length: 0)
        // Leading space trimmed; a long lead-in cut so the match stays visible.
        var start = 0
        while start < first.location, let u = UnicodeScalar(ns.character(at: start)), CharacterSet.whitespaces.contains(u) { start += 1 }
        let lead = 18
        var prefix = ""
        if first.location - start > lead { start = first.location - lead; prefix = "…" }
        var out = AttributedString(prefix)
        out.foregroundColor = p.dim
        var cursor = start
        let replacing = model.showReplace
        for (i, m) in hit.matches.enumerated() where m.location >= cursor {
            var plain = AttributedString(ns.substring(with: NSRange(location: cursor, length: m.location - cursor)))
            plain.foregroundColor = p.fg.opacity(0.8)
            out += plain
            let matched = ns.substring(with: m)
            var hitText = AttributedString(matched)
            hitText.foregroundColor = p.fg
            hitText.backgroundColor = (replacing ? Color(nsColor: p.lane(4)) : p.tint).opacity(0.22)
            if replacing { hitText.strikethroughStyle = .single }
            out += hitText
            if replacing, let s = model.search {
                var rep = AttributedString(s.replacement(for: m, in: hit.text, with: model.replacement))
                rep.foregroundColor = p.fg
                rep.backgroundColor = Color(nsColor: p.lane(3)).opacity(0.25)
                out += rep
            }
            cursor = NSMaxRange(m)
            if i > 20 { break }
        }
        var rest = AttributedString(ns.substring(from: min(cursor, ns.length)))
        rest.foregroundColor = p.fg.opacity(0.8)
        out += rest
        return out
    }
}
