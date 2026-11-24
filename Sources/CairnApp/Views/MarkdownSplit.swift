import AppKit
import EditorCore
import MarkdownRender
import SwiftUI

/// Source on the left, native preview on the right. The preview re-renders
/// ~120 ms after typing pauses, off the main thread.
struct MarkdownSplit: View {
    @ObservedObject var doc: Document
    let controller: EditorController
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Picker("", selection: $ws.markdownMode) {
                    Image(systemName: "doc.plaintext").tag(WorkspaceModel.MarkdownMode.editor).help("Editor only")
                    Image(systemName: "rectangle.split.2x1").tag(WorkspaceModel.MarkdownMode.split).help("Split")
                    Image(systemName: "eye").tag(WorkspaceModel.MarkdownMode.preview).help("Preview only")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 120)
                .controlSize(.small)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            HStack(spacing: 0) {
                if ws.markdownMode != .preview {
                    EditorHost(controller: controller, ws: ws)
                }
                if ws.markdownMode == .split { Rectangle().fill(p.hairline).frame(width: 1) }
                if ws.markdownMode != .editor {
                    MarkdownPreview(doc: doc, controller: controller)
                }
            }
        }
        .animation(Motion.quick, value: ws.markdownMode)
    }
}

struct MarkdownPreview: NSViewRepresentable {
    @ObservedObject var doc: Document
    let controller: EditorController
    @EnvironmentObject var theme: ThemeStore

    final class Coordinator {
        var textView: NSTextView?
        var pending: DispatchWorkItem?
        var generation = 0
        var themeID = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = true
        let tv = NSTextView(usingTextLayoutManager: true)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.textContainerInset = NSSize(width: 36, height: 28)
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.linkTextAttributes = [.foregroundColor: theme.palette.accent, .cursor: NSCursor.pointingHand]
        scroll.documentView = tv
        context.coordinator.textView = tv
        let coordinator = context.coordinator
        // Re-render when the source changes (debounced).
        doc.textChanged = { [weak controller] in
            guard let controller else { return }
            Self.schedule(coordinator, text: controller.text, palette: ThemeStore.shared.palette, base: doc.url.deletingLastPathComponent(), delay: 0.12)
        }
        Self.schedule(coordinator, text: controller.text, palette: theme.palette, base: doc.url.deletingLastPathComponent(), delay: 0)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let p = theme.palette
        scroll.backgroundColor = p.background
        context.coordinator.textView?.backgroundColor = p.background
        if context.coordinator.themeID != p.theme.id {
            context.coordinator.themeID = p.theme.id
            Self.schedule(context.coordinator, text: controller.text, palette: p, base: doc.url.deletingLastPathComponent(), delay: 0)
        }
    }

    static func schedule(_ c: Coordinator, text: String, palette: Palette, base: URL, delay: TimeInterval) {
        c.pending?.cancel()
        c.generation += 1
        let gen = c.generation
        let style = MarkdownStyle(text: palette.text, secondary: palette.secondaryText, accent: palette.accent,
                                  codeBackground: palette.text.withAlphaComponent(0.05)) { palette.syntaxColor($0.rawValue) }
        let work = DispatchWorkItem {
            let renderer = MarkdownRenderer(style: style, baseURL: base)
            DispatchQueue.global(qos: .userInitiated).async {
                let rendered = renderer.render(text)
                DispatchQueue.main.async {
                    guard gen == c.generation, let tv = c.textView else { return }
                    let y = tv.enclosingScrollView?.contentView.bounds.origin.y ?? 0
                    tv.textStorage?.setAttributedString(rendered)
                    tv.scroll(NSPoint(x: 0, y: y))
                }
            }
        }
        c.pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
