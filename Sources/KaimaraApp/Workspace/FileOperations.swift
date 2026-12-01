import AppKit
import SwiftUI

/// Creating, renaming and trashing files in the open folder, from the file
/// tree (names are typed in place, in the tree) and from the File menu.
/// The real path (symlinks resolved), so /tmp/x and /private/tmp/x compare equal.
func realPath(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

extension WorkspaceModel {
    /// A name being typed in the file tree.
    struct Naming: Equatable {
        enum Kind: Equatable { case newFile, newFolder, rename(URL) }
        var kind: Kind
        /// The folder the new item goes in (for rename: the item's folder).
        var parent: URL
    }

    /// The folder new items go in by default: the active file's folder, else the root.
    var defaultNewItemFolder: URL {
        if case .document(let url) = activeContent { return url.deletingLastPathComponent().standardizedFileURL }
        return root
    }

    /// Starts typing a name for a new file or folder in `folder` (shown in the tree).
    func beginNewItem(folder: Bool, in parent: URL? = nil) {
        let dir = (parent ?? defaultNewItemFolder).standardizedFileURL
        if !showSidebar { withAnimation(Motion.panel) { showSidebar = true } }
        reveal(folder: dir)
        naming = Naming(kind: folder ? .newFolder : .newFile, parent: dir)
    }

    func beginRename(_ url: URL) {
        naming = Naming(kind: .rename(url.standardizedFileURL), parent: url.deletingLastPathComponent().standardizedFileURL)
    }

    /// Finishes the name being typed. Paths like `src/util/a.swift` create the
    /// folders in between. Returns an error message to show, or nil when done.
    @discardableResult
    func commitNaming(_ raw: String) -> String? {
        guard let n = naming else { return nil }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { naming = nil; return nil }
        if name.hasPrefix("/") || name.split(separator: "/").contains("..") { return "Use a name inside this folder." }
        let fm = FileManager.default
        do {
            switch n.kind {
            case .newFile, .newFolder:
                let url = n.parent.appendingPathComponent(name).standardizedFileURL
                guard url.path.hasPrefix(root.path + "/") else { return "Use a name inside this folder." }
                if fm.fileExists(atPath: url.path) { return "“\(name)” already exists." }
                if n.kind == .newFolder {
                    try fm.createDirectory(at: url, withIntermediateDirectories: true)
                } else {
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard fm.createFile(atPath: url.path, contents: Data()) else { return "Couldn't create “\(name)”." }
                }
                naming = nil
                treeChanged(url)
                if n.kind == .newFile { open(url); DispatchQueue.main.async { [weak self] in self?.activeDocument?.controller?.focus() } }
            case .rename(let old):
                guard !name.contains("/") else { return "A name can't contain “/”." }
                let new = old.deletingLastPathComponent().appendingPathComponent(name).standardizedFileURL
                if new == old { naming = nil; return nil }
                if fm.fileExists(atPath: new.path), new.path.lowercased() != old.path.lowercased() { return "“\(name)” already exists." }
                if let doc = documents[old], doc.isDirty { return "Save “\(old.lastPathComponent)” before renaming it." }
                try fm.moveItem(at: old, to: new)
                naming = nil
                retarget(from: old, to: new)
                treeChanged(new)
            }
        } catch {
            return error.localizedDescription
        }
        return nil
    }

    func cancelNaming() { naming = nil }

    /// Moves a file or folder to the Trash (undoable in Finder), closing its tabs.
    func trash(_ url: URL) {
        let url = url.standardizedFileURL
        let inside = documents.keys.filter { realPath($0) == realPath(url) || realPath($0).hasPrefix(realPath(url) + "/") }
        let dirty = inside.filter { documents[$0]?.isDirty == true }
        let alert = NSAlert()
        alert.messageText = "Move “\(url.lastPathComponent)” to the Trash?"
        alert.informativeText = dirty.isEmpty ? "You can put it back from the Trash in Finder."
            : "It has unsaved changes, which will be lost."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            NSAlert(error: error).runModal(); return
        }
        for u in inside {
            documents[u]?.isDirty = false
            if let t = tabs.first(where: { $0.content == .document(u) }) { close(t.id) }
            documents[u] = nil
        }
        treeChanged(url)
    }

    func revealInFinder(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func copyPath(_ url: URL, relative: Bool) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(relative ? relativePath(url) : url.path, forType: .string)
    }

    // MARK: Helpers

    /// Expands the tree down to `folder` so a new item shows where it goes.
    func reveal(folder: URL) {
        let rootPath = realPath(root)
        var chain: [String] = []
        var u = URL(fileURLWithPath: realPath(folder))
        while u.path.hasPrefix(rootPath + "/") { chain.insert(u.path, at: 0); u = u.deletingLastPathComponent() }
        var node: FileNode? = rootNode
        for dir in chain {
            if node?.children == nil { node?.loadChildren() }
            node = node?.children?.first { realPath($0.url) == dir }
            if let node, node.isDirectory { node.isExpanded = true; if node.children == nil { node.loadChildren() } }
        }
    }

    /// Re-reads every loaded folder from the root down to `folder`.
    func reloadTree(down to: URL) {
        rootNode.loadChildren()
        var node: FileNode? = rootNode
        let rootPath = realPath(root)
        var u = URL(fileURLWithPath: realPath(to))
        var chain: [String] = []
        while u.path.hasPrefix(rootPath + "/") { chain.insert(u.path, at: 0); u = u.deletingLastPathComponent() }
        for p in chain {
            node = node?.children?.first { realPath($0.url) == p }
            if let node, node.children != nil { node.loadChildren() }
        }
    }

    /// Refreshes the tree around a created, renamed or removed item now,
    /// without waiting for the file watcher.
    private func treeChanged(_ url: URL) {
        reloadTree(down: url.deletingLastPathComponent())
        reveal(folder: url.deletingLastPathComponent())
        scheduleStatus()
    }

    /// Open tabs follow a rename (a file, or files inside a renamed folder), in place.
    private func retarget(from old: URL, to new: URL) {
        let oldReal = realPath(old)
        for u in Array(documents.keys) where realPath(u) == oldReal || realPath(u).hasPrefix(oldReal + "/") {
            let moved = URL(fileURLWithPath: new.path + realPath(u).dropFirst(oldReal.count)).standardizedFileURL
            documents[u] = nil
            documents[moved] = Document(url: moved)
            if let i = tabs.firstIndex(where: { $0.content == .document(u) }) { tabs[i].content = .document(moved) }
        }
    }
}
