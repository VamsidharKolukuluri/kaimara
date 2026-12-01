import AppKit
import MarkdownRender
import SwiftUI
import Themes
import UniformTypeIdentifiers

/// Exporting the active document (Markdown to PDF or HTML; LaTeX to PDF).
/// PDFs need no export: they already are one.
extension WorkspaceModel {
    enum ExportFormat: String, CaseIterable {
        case pdf = "PDF", html = "HTML"
        var ext: String { rawValue.lowercased() }
        var type: UTType { self == .pdf ? .pdf : .html }
    }

    /// What the active document can be exported as (empty: no Export button).
    var exportFormats: [ExportFormat] {
        guard let doc = activeDocument else { return [] }
        if doc.kind == .markdown { return [.pdf, .html] }
        if doc.isLaTeX { return [.pdf] }
        return []
    }

    /// Asks where to save, writes the export, then shows it: in a tab when it
    /// lands inside this folder, otherwise in Finder.
    func exportActive(_ format: ExportFormat) {
        guard let doc = activeDocument, exportFormats.contains(format) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.type]
        panel.directoryURL = doc.url.deletingLastPathComponent()
        panel.nameFieldStringValue = doc.url.deletingPathExtension().lastPathComponent + "." + format.ext
        panel.prompt = "Export"
        panel.message = "Export \(doc.name) as \(format.rawValue)"
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        Task { await exportAndShow(doc, as: format, to: dest) }
    }

    func exportAndShow(_ doc: Document, as format: ExportFormat, to dest: URL) async {
        do {
            try await export(doc, as: format, to: dest)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't export \(doc.name)"
            alert.informativeText = "\(error)"
            alert.runModal()
            return
        }
        if realPath(dest).hasPrefix(realPath(root) + "/") {
            reloadTree(down: dest.deletingLastPathComponent())
            if format == .pdf { open(dest) } else { revealInFinder(dest) }
        } else {
            revealInFinder(dest)
        }
    }

    func export(_ doc: Document, as format: ExportFormat, to dest: URL) async throws {
        let text = try doc.controller?.text ?? String(contentsOf: doc.url, encoding: .utf8)
        if doc.isLaTeX {
            try await LaTeX.exportPDF(doc: doc, text: text, to: dest)
            return
        }
        switch format {
        case .pdf:
            // The preview's rendering in the light Paper theme, on white pages.
            let paper = Palette(ThemeLibrary.theme(id: ThemeLibrary.defaultLightID) ?? ThemeStore.shared.palette.theme)
            let style = MarkdownStyle(text: paper.text, secondary: paper.secondaryText, accent: paper.accent,
                                      codeBackground: paper.text.withAlphaComponent(0.05), bodySize: 11.5) { paper.syntaxColor($0.rawValue) }
            let rendered = MarkdownRenderer(style: style, baseURL: doc.url.deletingLastPathComponent()).render(text)
            try MarkdownExport.pdf(rendered, to: dest)
        case .html:
            let html = MarkdownExport.html(text, title: doc.url.deletingPathExtension().lastPathComponent)
            try Data(html.utf8).write(to: dest, options: .atomic)
        }
    }
}

/// The Export button at the top right: one click when there is one format,
/// a small menu when there are several.
struct ExportButton: View {
    @ObservedObject var ws: WorkspaceModel
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let formats = ws.exportFormats
        if !formats.isEmpty {
            Button {
                if formats.count == 1 { ws.exportActive(formats[0]) } else { showMenu(formats) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 11.5, weight: .medium))
                    Text("Export").font(.system(size: 11.5))
                }
                .foregroundStyle(hover ? theme.palette.fg : theme.palette.dim)
                .padding(.horizontal, 8).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.palette.fg.opacity(hover ? 0.06 : 0)))
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help(formats.count == 1 ? "Export as \(formats[0].rawValue)  ⇧⌘E" : "Export as PDF (⇧⌘E) or HTML")
            .transition(.opacity)
        }
    }

    private func showMenu(_ formats: [WorkspaceModel.ExportFormat]) {
        let menu = NSMenu()
        for f in formats {
            let item = NSMenuItem(title: "Export as \(f.rawValue)…", action: #selector(MenuTarget.run(_:)), keyEquivalent: "")
            item.target = MenuTarget.shared
            item.representedObject = { [weak ws] in ws?.exportActive(f) } as () -> Void
            menu.addItem(item)
        }
        guard let event = NSApp.currentEvent, let view = event.window?.contentView else { return }
        menu.popUp(positioning: nil, at: view.convert(event.locationInWindow, from: nil), in: view)
    }
}

/// Runs a closure stored on an NSMenuItem.
final class MenuTarget: NSObject {
    static let shared = MenuTarget()
    @objc func run(_ item: NSMenuItem) { (item.representedObject as? () -> Void)?() }
}
