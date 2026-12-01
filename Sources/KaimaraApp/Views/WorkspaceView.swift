import AppKit
import EditorCore
import SwiftUI

struct WorkspaceView: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject private var layout = PanelLayout.shared
    @EnvironmentObject var theme: ThemeStore
    @State private var dragStart: CGFloat?

    var body: some View {
        let p = theme.palette
        GeometryReader { geo in
        // The panels keep the size they were dragged to, but never squeeze
        // the editor below a width it can work in (a small window, both panels open).
        let total = geo.size.width
        let wantRight = ws.rightPanel == nil ? 0 : (ws.rightPanel == .debug ? layout.debugWidth : layout.rightWidth)
        let sidebarWidth = ws.showSidebar ? clamp(layout.sidebarWidth, PanelLayout.sidebarRange.lowerBound...max(PanelLayout.sidebarRange.lowerBound, total - PanelLayout.minEditor - min(wantRight, PanelLayout.rightRange.lowerBound))) : 0
        let rightWidth = clamp(ws.rightPanel == .debug ? layout.debugWidth : layout.rightWidth, PanelLayout.rightRange.lowerBound...max(PanelLayout.rightRange.lowerBound, total - PanelLayout.minEditor - sidebarWidth))
        HStack(spacing: 0) {
            if ws.showSidebar {
                Sidebar(ws: ws)
                    .frame(width: sidebarWidth)
                    .background(VisualEffect(material: .sidebar).overlay(Color(nsColor: p.sidebar).opacity(0.55)))
                    .transition(.move(edge: .leading).combined(with: .opacity))
                ResizeDivider(onDrag: { d in
                    if dragStart == nil { dragStart = sidebarWidth }
                    layout.sidebarWidth = clamp((dragStart ?? 240) + d, PanelLayout.sidebarRange)
                }, onEnd: { dragStart = nil }, onReset: { layout.sidebarWidth = 240 })
            }
            VStack(spacing: 0) {
                TabBar(ws: ws, leadingInset: ws.showSidebar ? 8 : 76)
                Rectangle().fill(p.hairline).frame(height: 1)
                ContentArea(ws: ws)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                TerminalPanel(terminal: ws.terminal, editor: { [weak ws] in ws?.activeDocument?.controller?.textView })
                StatusBar(ws: ws)
            }
            .background(p.bg)
            if let panel = ws.rightPanel {
                ResizeDivider(onDrag: { d in
                    if dragStart == nil { dragStart = rightWidth }
                    if ws.rightPanel == .debug { layout.debugWidth = clamp((dragStart ?? 620) - d, PanelLayout.debugRange) }
                    else { layout.rightWidth = clamp((dragStart ?? 340) - d, PanelLayout.rightRange) }
                }, onEnd: { dragStart = nil }, onReset: { if ws.rightPanel == .debug { layout.debugWidth = 620 } else { layout.rightWidth = 340 } })
                Group {
                    switch panel {
                    case .git: SourceControlPanel(ws: ws)
                    case .agent: AgentPanel(agent: ws.agent)
                    case .debug: DebugPanel(ws: ws, debug: ws.debug, session: ws.debug.session, trace: ws.trace)
                    }
                }
                .frame(width: rightWidth)
                .background(p.panelBG)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        }
        .ignoresSafeArea()
    }
}

struct ContentArea: View {
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        Group {
            switch ws.activeContent {
            case .document(let url):
                if let doc = ws.documents[url] { DocumentView(doc: doc, ws: ws).id(url) }
            case .diff(let path, let staged):
                DiffTab(ws: ws, path: path, staged: staged).id("\(path)\(staged)")
            case .commitDiff(let oid, let path):
                CommitDiffTab(ws: ws, oid: oid, path: path).id(oid + path)
            case .history:
                HistoryView(ws: ws)
            case .agentChanges:
                AgentReviewTab(ws: ws, agent: ws.agent)
            case nil:
                EmptyEditor()
            }
        }
    }
}

struct EmptyEditor: View {
    @EnvironmentObject var theme: ThemeStore
    var body: some View {
        VStack(spacing: 14) {
            KaimaraMark(palette: theme.palette).frame(width: 36, height: 36).opacity(0.7)
            HStack(spacing: 18) {
                KeyHint(keys: "⌘P", label: "open file")
                KeyHint(keys: "⌘K", label: "commands")
                KeyHint(keys: "⇧⌘A", label: "agent")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Picks the view for a file by type.
struct DocumentView: View {
    @ObservedObject var doc: Document
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var find: FindModel
    @EnvironmentObject var theme: ThemeStore

    init(doc: Document, ws: WorkspaceModel) {
        self.doc = doc; self.ws = ws; self.find = ws.find
    }

    var body: some View {
        content
            .overlay(alignment: .topTrailing) {
                if find.visible, let c = doc.controller, find.controller === c {
                    FindBar(model: find)
                        .padding(.top, 8).padding(.trailing, 22)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(Motion.quick, value: find.visible)
            .onAppear { ws.debug.attach() }
    }

    @ViewBuilder private var content: some View {
        switch doc.kind {
        case .code:
            if let c = doc.editor(palette: theme.palette, glow: theme.glowEnabled) {
                VStack(spacing: 0) {
                    AgentChangesStrip(agent: ws.agent, doc: doc, path: ws.relativePath(doc.url), controller: c)
                    if doc.isLaTeX {
                        LaTeXSplit(doc: doc, controller: c, ws: ws, build: doc.latex)
                    } else {
                        EditorHost(controller: c, ws: ws)
                    }
                }
            } else { message }
        case .markdown:
            if let c = doc.editor(palette: theme.palette, glow: theme.glowEnabled) {
                VStack(spacing: 0) {
                    AgentChangesStrip(agent: ws.agent, doc: doc, path: ws.relativePath(doc.url), controller: c)
                    MarkdownSplit(doc: doc, controller: c, ws: ws)
                }
            } else { message }
        case .pdf:
            PDFViewer(url: doc.url)
        case .image:
            ImageViewer(url: doc.url)
        case .binary:
            Text("Binary file — not shown.").foregroundStyle(theme.palette.dim).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var message: some View {
        Text(doc.loadError ?? "Binary file — not shown.").foregroundStyle(theme.palette.dim)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Hosts an EditorController's scroll view and keeps it in sync with theme and settings.
struct EditorHost: NSViewRepresentable {
    let controller: EditorController
    let ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore
    @EnvironmentObject var app: AppModel

    func makeNSView(context: Context) -> NSView {
        let container = EditorContainer()
        install(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if controller.scrollView.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            install(in: container)
        }
        // Cheap no-ops unless the theme or caret settings actually changed.
        controller.applyIfChanged(palette: theme.palette, glow: theme.glowEnabled)
        controller.setCaretStyle(CaretStyle(rawValue: app.caretStyleRaw) ?? .smooth, reduceMotion: Motion.reduce)
    }

    private func install(in container: NSView) {
        let sv = controller.scrollView
        sv.frame = container.bounds
        sv.autoresizingMask = [.width, .height]
        container.addSubview(sv)
        controller.onCaretMove = { [weak ws] line, col in ws?.caret.update(line: line, column: col) }
        controller.onEdit = { [weak ws, weak controller] in if let controller { ws?.editorEdited(controller); ws?.trace.edited(controller) } }
        DispatchQueue.main.async { [weak ws] in
            ws?.activeEditorChanged()
            ws?.pushAgentChanges()
            controller.focus()
            controller.highlightVisible(force: true)
            controller.updateCaret(typing: false)
        }
    }
}

/// Holds the editor's scroll view, sized to fill it on every layout and
/// clipped to it (macOS 14 views no longer clip by default, which let the
/// line-number ruler draw up over the tab bar).
final class EditorContainer: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        for v in subviews where v.frame != bounds { v.frame = bounds }
    }

    /// A strip appearing above the editor changes only its height; the line
    /// numbers are drawn relative to it, so redraw them.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        for case let sv as NSScrollView in subviews {
            sv.frame = bounds
            // After the layout pass that moved it, not during it.
            DispatchQueue.main.async { [weak sv] in
                guard let ruler = sv?.verticalRulerView else { return }
                ruler.needsDisplay = true
                ruler.displayIfNeeded()
            }
        }
    }
}

struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

struct ImageViewer: View {
    let url: URL
    var body: some View {
        if let img = NSImage(contentsOf: url) {
            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: img).padding(24)
            }
        } else {
            Text("Couldn't open this image.")
        }
    }
}

/// ▶ Run in the tab bar, where Export sits for documents: runs the active
/// source file in the terminal (⌘R); while it runs, the same button stops it.
struct RunButton: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var terminal: TerminalModel
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        if let doc = ws.activeDocument, let recipe = ws.runRecipe(for: doc) {
            let running = terminal.runningFile == doc.url.standardizedFileURL
            // The last run found the language missing: the button offers to install it.
            let missing = running ? nil : ws.missingTool.flatMap { $0.file == doc.url.standardizedFileURL ? $0 : nil }
            let p = theme.palette
            Button {
                if running { terminal.stopRun() } else if missing != nil { ws.installMissingTool() } else { ws.runActive() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: running ? "stop.fill" : missing != nil ? "arrow.down.circle" : "play.fill")
                        .font(.system(size: running ? 9 : missing != nil ? 11.5 : 10, weight: .medium))
                    Text(running ? "Stop" : missing?.label ?? "Run").font(.system(size: 11.5))
                }
                .foregroundStyle(running || missing != nil ? p.tint : (hover ? p.fg : p.dim))
                .padding(.horizontal, 8).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(hover ? 0.06 : 0)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .animation(Motion.quick, value: running)
            .animation(Motion.quick, value: missing)
            .help(running ? "Stop  ⌘." : missing.map { $0.recipe.isApple ? "macOS downloads Apple's Command Line Tools" : "Downloads \($0.recipe.name) into Kaimara's own folder, then runs the file" } ?? "Run  ⌘R\n\(recipe.command)")
            .transition(.opacity)
        }
    }
}

/// Trace in the tab bar, beside Run, for the languages that can be traced.
struct TraceButton: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var trace: TraceModel
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        if trace.activeLanguage != nil {
            let p = theme.palette
            let busy = trace.phase == .tracing
            Button {
                ws.debug.mode = .trace
                withAnimation(Motion.panel) { ws.rightPanel = .debug }
                trace.start()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").font(.system(size: 10.5, weight: .medium))
                    Text("Trace").font(.system(size: 11.5))
                }
                .foregroundStyle(busy ? p.tint : (hover ? p.fg : p.dim))
                .padding(.horizontal, 8).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(hover ? 0.06 : 0)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .onHover { hover = $0 }
            .help("Record the run and step through it, forwards and backwards  ⇧⌘T")
            .transition(.opacity)
        }
    }
}

func clamp(_ v: CGFloat, _ r: ClosedRange<CGFloat>) -> CGFloat { min(max(v, r.lowerBound), r.upperBound) }
