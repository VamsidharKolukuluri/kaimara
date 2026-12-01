import Agent
import AppKit
import SwiftUI

/// ⌘F: find (and replace) in the open file. Every match is highlighted in
/// the text, the current one stronger; the count, next and previous, and the
/// same Aa / ab / .* options as project search.
@MainActor
final class FindModel: ObservableObject {
    @Published var visible = false
    @Published var query = "" { didSet { if query != oldValue { recompute(move: true) } } }
    @Published var replacement = ""
    @Published var showReplace = false
    @Published var caseSensitive = false { didSet { recompute(move: true) } }
    @Published var wholeWord = false { didSet { recompute(move: true) } }
    @Published var regex = false { didSet { recompute(move: true) } }
    @Published private(set) var matches: [NSRange] = []
    @Published private(set) var current: Int?
    @Published private(set) var error: String?
    @Published var focusRequest = 0
    /// The editor being searched.
    weak var controller: EditorController?
    /// Where typing a query searches from (the selection when the bar opened).
    private var anchor = 0
    private(set) var search: ProjectSearch?
    /// Called whenever the highlights should be repainted.
    var onChange: () -> Void = {}
    let limit = 20_000

    var currentRange: NSRange? { current.flatMap { matches.indices.contains($0) ? matches[$0] : nil } }

    func open(on c: EditorController?, replace: Bool) {
        controller = c
        if let c {
            let sel = c.textView.selectedRange()
            anchor = sel.location
            if sel.length > 0, sel.length < 300 {
                let s = (c.text as NSString).substring(with: sel)
                if !s.contains("\n") {
                    if NSApp.keyWindow?.firstResponder is NSText, !(NSApp.keyWindow?.firstResponder === c.textView) {
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
                    query = s
                }
            }
        }
        if replace { showReplace = true }
        visible = true
        recompute(move: true)
        focusRequest += 1
    }

    func close() {
        visible = false
        onChange()
        controller?.focus()
    }

    /// Re-runs the search over the editor's text. `move`: select the first
    /// match from the anchor (while typing a query); otherwise keep the
    /// current match if it is still there (after an edit).
    func recompute(move: Bool) {
        guard visible, let c = controller, !query.isEmpty else {
            matches = []; current = nil; error = nil; search = nil
            onChange(); return
        }
        do {
            let s = try ProjectSearch(.init(query: query, caseSensitive: caseSensitive, wholeWord: wholeWord, regex: regex))
            search = s
            error = nil
            let old = currentRange
            matches = s.ranges(in: c.text, limit: limit)
            if move {
                current = matches.isEmpty ? nil : (matches.firstIndex { $0.location >= anchor } ?? 0)
                reveal()
            } else if let old {
                current = matches.firstIndex { $0.location >= old.location }
            }
        } catch {
            search = nil; matches = []; current = nil
            self.error = "Invalid regular expression"
        }
        onChange()
    }

    func next() { step(forward: true) }
    func previous() { step(forward: false) }

    private func step(forward: Bool) {
        guard let c = controller, !matches.isEmpty else { NSSound.beep(); return }
        let sel = c.textView.selectedRange()
        if forward {
            current = matches.firstIndex { $0.location > sel.location } ?? 0
        } else {
            current = matches.lastIndex { $0.location < sel.location } ?? matches.count - 1
        }
        anchor = currentRange?.location ?? anchor
        reveal()
        onChange()
    }

    /// Selects the current match and scrolls to it (focus stays in the bar).
    private func reveal() {
        guard let c = controller, let r = currentRange else { return }
        c.textView.setSelectedRange(r)
        c.textView.scrollRangeToVisible(r)
    }

    /// Replaces the current match, then moves to the next one.
    func replaceCurrent() {
        guard let c = controller, let s = search, let r = currentRange else { return }
        guard let edit = s.edits(in: c.text, with: replacement).first(where: { $0.range == r }) else { return }
        c.applyEdits([edit])
        anchor = r.location + (edit.text as NSString).length
        recompute(move: true)
    }

    func replaceAll() {
        guard let c = controller, let s = search else { return }
        let n = c.applyEdits(s.edits(in: c.text, with: replacement), actionName: "Replace All")
        if n == 0 { NSSound.beep() }
        recompute(move: false)
    }

    var summary: String {
        if let error { return error }
        if query.isEmpty { return "" }
        if matches.isEmpty { return "No results" }
        let more = matches.count >= limit ? "+" : ""
        return current.map { "\($0 + 1) of \(matches.count)\(more)" } ?? "\(matches.count)\(more) found"
    }
}

// MARK: Workspace wiring

extension WorkspaceModel {
    /// ⌘F (⌥⌘F with Replace open).
    func showFind(replace: Bool = false) {
        guard let c = activeDocument?.controller else { NSSound.beep(); return }
        find.open(on: c, replace: replace)
    }

    /// Repaints match highlights: the find bar's in its editor; otherwise the
    /// project search's in the active editor while Search is showing; none
    /// elsewhere.
    func refreshEditorHighlights() {
        let active = activeDocument?.controller
        for d in documents.values {
            guard let c = d.controller else { continue }
            if c === active, find.visible, find.controller === c {
                c.setFindHighlights(find.matches, current: find.currentRange)
            } else if c === active, showSidebar, sidebarMode == .search, let s = search.search {
                c.setFindHighlights(s.ranges(in: c.text, limit: 5_000), current: nil)
            } else {
                c.setFindHighlights([], current: nil)
            }
        }
    }

    /// The active editor changed (tab switch, or an editor appeared): find follows it.
    func activeEditorChanged() {
        let c = activeDocument?.controller
        if find.visible {
            if let c {
                if find.controller !== c { find.controller = c; find.recompute(move: false) }
            } else {
                find.visible = false
            }
        }
        refreshEditorHighlights()
    }

    /// After an edit in `c`: refresh its highlights shortly (typing stays light).
    func editorEdited(_ c: EditorController) {
        highlightRefresh?.cancel()
        let item = DispatchWorkItem { [weak self, weak c] in
            guard let self, let c else { return }
            if self.find.visible, self.find.controller === c { self.find.recompute(move: false) } else { self.refreshEditorHighlights() }
        }
        highlightRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: item)
    }
}

// MARK: The bar

struct FindBar: View {
    @ObservedObject var model: FindModel
    @EnvironmentObject var theme: ThemeStore
    @FocusState private var focus: Field?
    enum Field { case find, replace }

    var body: some View {
        let p = theme.palette
        HStack(alignment: .top, spacing: 4) {
            QuietButton(symbol: model.showReplace ? "chevron.down" : "chevron.right", help: "Toggle Replace  ⌥⌘F") {
                withAnimation(Motion.quick) { model.showReplace.toggle() }
                if model.showReplace { focus = .replace }
            }
            .frame(width: 18, height: 26)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    field(.find, "Find", text: $model.query) {
                        FindToggle(label: "Aa", help: "Match Case", isOn: $model.caseSensitive)
                        FindToggle(label: "ab", underline: true, help: "Match Whole Word", isOn: $model.wholeWord)
                        FindToggle(label: ".*", help: "Use Regular Expression", isOn: $model.regex)
                    }
                    .frame(width: 250)
                    Text(model.summary)
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(model.error != nil || (model.matches.isEmpty && !model.query.isEmpty) ? Color(nsColor: p.lane(4)) : p.dim)
                        .frame(width: 74, alignment: .leading).lineLimit(1)
                    QuietButton(symbol: "arrow.up", help: "Previous Match  ⇧↩ / ⇧⌘G") { model.previous() }
                    QuietButton(symbol: "arrow.down", help: "Next Match  ↩ / ⌘G") { model.next() }
                    QuietButton(symbol: "xmark", help: "Close  Esc") { model.close() }
                }
                if model.showReplace {
                    HStack(spacing: 4) {
                        field(.replace, "Replace", text: $model.replacement) { EmptyView() }
                            .frame(width: 250)
                        QuietButton(title: "Replace", help: "Replace this match  ↩") { model.replaceCurrent() }
                            .disabled(model.currentRange == nil)
                        QuietButton(title: "All", help: "Replace all matches in this file  ⌥⌘↩") { model.replaceAll() }
                            .disabled(model.matches.isEmpty)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 9).fill(p.panelBG))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(p.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 3)
        .onAppear { focus = .find }
        .onChange(of: model.focusRequest) { focus = .find; selectAllInField() }
    }

    private func field<Trailing: View>(_ f: Field, _ prompt: String, text: Binding<String>,
                                       @ViewBuilder trailing: () -> Trailing) -> some View {
        let p = theme.palette
        let on = focus == f
        return HStack(spacing: 2) {
            TextField("", text: text, prompt: Text(prompt).foregroundStyle(p.dim.opacity(0.75)))
                .textFieldStyle(.plain).font(.system(size: 12.5)).focused($focus, equals: f)
                .onSubmit {
                    let mods = NSEvent.modifierFlags
                    if f == .find {
                        if mods.contains(.shift) { model.previous() } else { model.next() }
                    } else if mods.contains(.command) && mods.contains(.option) {
                        model.replaceAll()
                    } else {
                        model.replaceCurrent()
                    }
                    focus = f
                }
                .onExitCommand { model.close() }
            trailing()
        }
        .padding(.leading, 8).padding(.trailing, 3).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(on ? 0.075 : 0.05)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? p.tint.opacity(0.45) : .clear, lineWidth: 1))
    }

    /// ⌘F again with the bar open: select the query so typing replaces it.
    private func selectAllInField() {
        DispatchQueue.main.async {
            (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectAll(nil)
        }
    }
}

/// A tiny on/off chip inside a field (Aa, ab, .*).
struct FindToggle: View {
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
