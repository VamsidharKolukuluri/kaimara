import AppKit
import PDFKit
import SwiftUI
import Typeset

/// The LaTeX build for one document: rebuilt shortly after typing stops (from
/// the editor's text, saved or not), into a cache folder; the latest PDF and
/// its errors are published for the preview.
@MainActor
final class LaTeXBuild: ObservableObject {
    enum State: Equatable { case idle, building, built, failed, noEngine }
    unowned let doc: Document
    @Published private(set) var state: State = .idle
    @Published private(set) var pdf: URL?
    /// Bumped on every successful build so the preview reloads.
    @Published private(set) var revision = 0
    @Published private(set) var issues: [TeX.Issue] = []
    @Published private(set) var log = ""
    @Published private(set) var seconds: Double = 0
    private(set) var engine: TeX.Engine? = TeX.findEngine()
    private var builtText: String?
    private var pending: DispatchWorkItem?
    private var task: Task<TeX.Result?, Never>?

    init(doc: Document) { self.doc = doc }

    var engineName: String { engine?.name ?? "none" }

    /// After an edit: rebuild once typing pauses.
    func schedule(delay: TimeInterval = 1.2) {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in Task { await self?.build() } }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Builds now (unless this exact text was just built). Returns the result.
    @discardableResult
    func build(force: Bool = false) async -> TeX.Result? {
        pending?.cancel()
        if engine == nil { engine = TeX.findEngine() }
        guard let engine else { state = .noEngine; return nil }
        let text = doc.controller?.text ?? ((try? String(contentsOf: doc.url, encoding: .utf8)) ?? "")
        if !force, text == builtText, state == .built, let pdf { return TeX.Result(pdf: pdf, log: log, issues: issues, engine: engine) }
        task?.cancel()
        state = .building
        let source = doc.url
        let start = Date()
        let t = Task { try? await TeX.compile(text, source: source, engine: engine) }
        task = t
        let result = await t.value
        guard !t.isCancelled else { return nil }
        seconds = Date().timeIntervalSince(start)
        guard let result else { state = .failed; issues = [.init(line: nil, message: "\(engine.name) could not be started.")]; return nil }
        log = result.log
        issues = result.issues
        if let p = result.pdf {
            pdf = p; builtText = text; revision += 1; state = .built
        } else {
            state = .failed
            if issues.isEmpty { issues = [.init(line: nil, message: "The build failed; see the log.")] }
        }
        return result
    }
}

/// Source on the left, the compiled PDF on the right (or either alone), with
/// the build state and errors under the preview.
struct LaTeXSplit: View {
    @ObservedObject var doc: Document
    let controller: EditorController
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var build: LaTeXBuild
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                status
                Spacer()
                QuietButton(title: "Build", symbol: "arrow.clockwise", help: "Build now (it also builds as you type)") {
                    Task { await build.build(force: true) }
                }
                QuietSegments(options: [
                    .init(.editor, symbol: "doc.plaintext", help: "Source only"),
                    .init(.split, symbol: "rectangle.split.2x1", help: "Source and preview"),
                    .init(.preview, symbol: "eye", help: "Preview only"),
                ], selection: $ws.markdownMode)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            HStack(spacing: 0) {
                if ws.markdownMode != .preview {
                    EditorHost(controller: controller, ws: ws)
                }
                if ws.markdownMode == .split { Rectangle().fill(p.hairline).frame(width: 1) }
                if ws.markdownMode != .editor {
                    VStack(spacing: 0) {
                        preview
                        if !build.issues.isEmpty && build.state != .building { issueList }
                    }
                }
            }
        }
        .animation(Motion.quick, value: ws.markdownMode)
        .onAppear {
            doc.textChanged = { [weak build] in build?.schedule() }
            if build.state == .idle { Task { await build.build() } }
        }
    }

    @ViewBuilder private var status: some View {
        let p = theme.palette
        HStack(spacing: 6) {
            switch build.state {
            case .building:
                ProgressView().controlSize(.mini)
                Text("Building with \(build.engineName)…")
            case .built:
                Image(systemName: "checkmark.circle").foregroundStyle(Color(nsColor: p.lane(3)))
                Text("Built with \(build.engineName) in \(String(format: "%.1f", build.seconds)) s")
            case .failed:
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Color(nsColor: p.lane(4)))
                Text(build.issues.count == 1 ? "1 error" : "\(build.issues.count) errors")
            case .noEngine:
                Image(systemName: "info.circle")
                Text("No LaTeX engine found. Install one with `brew install tectonic`, then press Build.")
                    .textSelection(.enabled)
            case .idle:
                EmptyView()
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(p.dim)
    }

    @ViewBuilder private var preview: some View {
        let p = theme.palette
        if build.pdf != nil {
            LaTeXPDFView(url: build.pdf, revision: build.revision, background: p.background)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "doc.richtext").font(.system(size: 26, weight: .light))
                Text(build.state == .building ? "Building the preview…" : "The preview appears after the first successful build.")
                    .font(.system(size: 12))
            }
            .foregroundStyle(p.dim)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(p.bg)
        }
    }

    private var issueList: some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(p.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(build.issues.enumerated()), id: \.offset) { _, issue in
                        Button {
                            if let l = issue.line { controller.goTo(line: l) }
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(issue.line.map { "Line \($0)" } ?? "Build")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Color(nsColor: p.lane(4)))
                                    .frame(width: 62, alignment: .leading)
                                Text(issue.message).font(.system(size: 11.5)).foregroundStyle(p.fg)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(issue.line == nil ? "" : "Go to the line")
                    }
                }
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 120)
        }
        .background(p.panelBG)
    }
}

/// The compiled PDF; keeps the reading position across rebuilds.
struct LaTeXPDFView: NSViewRepresentable {
    let url: URL?
    let revision: Int
    let background: NSColor

    final class Coordinator { var revision = -1 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let v = PDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.pageShadowsEnabled = true
        return v
    }

    func updateNSView(_ v: PDFView, context: Context) {
        v.backgroundColor = background
        guard context.coordinator.revision != revision, let url, let doc = PDFDocument(url: url) else { return }
        context.coordinator.revision = revision
        // Same page and spot after the reload.
        let page = v.currentPage.flatMap { v.document?.index(for: $0) }
        let point = v.currentDestination?.point
        let scale = v.scaleFactor
        let hadDoc = v.document != nil
        v.document = doc
        if hadDoc, let page, let target = doc.page(at: min(page, doc.pageCount - 1)) {
            v.scaleFactor = scale
            v.go(to: PDFDestination(page: target, at: point ?? .zero))
        }
    }
}

/// LaTeX export: a fresh build, copied to where the user chose.
enum LaTeX {
    @MainActor
    static func exportPDF(doc: Document, text: String, to dest: URL) async throws {
        guard let result = await doc.latex.build() else {
            throw MessageError(doc.latex.state == .noEngine
                ? "No LaTeX engine found. Install one with `brew install tectonic`."
                : (doc.latex.issues.first?.message ?? "The build failed."))
        }
        guard let pdf = result.pdf else {
            let first = result.issues.first.map { ($0.line.map { "Line \($0): " } ?? "") + $0.message } ?? "The build failed."
            throw MessageError(first)
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: pdf, to: dest)
    }
}

struct MessageError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
