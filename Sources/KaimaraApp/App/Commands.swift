import SwiftUI

/// Menu bar commands. Every one is also reachable from the ⌘K palette.
struct KaimaraCommands: Commands {
    @ObservedObject var app: AppModel
    @AppStorage("editor.autocomplete") private var autocomplete = true

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                Updates.showSettings()
                Task { await Updates.shared.check(manual: true) }
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("New File") { app.workspace?.beginNewItem(folder: false) }.keyboardShortcut("n")
                .disabled(app.workspace == nil)
            Button("New Folder") { app.workspace?.beginNewItem(folder: true) }.keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(app.workspace == nil)
            Divider()
            Button("Open Folder…") { app.chooseFolder() }.keyboardShortcut("o")
            Button("Close Folder") { app.closeFolder() }.disabled(app.workspace == nil)
            Divider()
            Button("Export as PDF…") { app.workspace?.exportActive(.pdf) }.keyboardShortcut("e", modifiers: [.command, .shift])
            Button("Export as HTML…") { app.workspace?.exportActive(.html) }
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { app.workspace?.saveActive() }.keyboardShortcut("s")
            Button("Close Tab") { app.workspace?.closeActive() }.keyboardShortcut("w")
        }
        // Kaimara's own find bar (highlights every match) instead of AppKit's.
        CommandGroup(replacing: .textEditing) {
            Button("Find…") { app.workspace?.showFind() }.keyboardShortcut("f")
            Button("Find and Replace…") { app.workspace?.showFind(replace: true) }.keyboardShortcut("f", modifiers: [.command, .option])
            Button("Find Next") { app.workspace?.find.next() }.keyboardShortcut("g")
            Button("Find Previous") { app.workspace?.find.previous() }.keyboardShortcut("g", modifiers: [.command, .shift])
            Button("Use Selection for Find") { app.workspace?.showFind() }.keyboardShortcut("e")
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Edit with Agent…") { app.workspace?.startInlineEdit() }
                .keyboardShortcut("i")
            Button("Add Selection to Chat") { app.workspace?.agent.addSelectionToChat() }
                .keyboardShortcut("l")
            Toggle("Autocomplete", isOn: $autocomplete)
            Divider()
            Button("Toggle Comment") { editor?.toggleComment() }.keyboardShortcut("/")
            Button("Indent") { editor?.indentLines() }.keyboardShortcut("]")
            Button("Outdent") { editor?.outdentLines() }.keyboardShortcut("[")
            // ⌥↑, ⌥↓ and ⇧⌥↓ are handled by the editor itself, so they keep their usual meaning in other text fields.
            Button("Move Line Up  ⌥↑") { editor?.moveLines(up: true) }
            Button("Move Line Down  ⌥↓") { editor?.moveLines(up: false) }
            Button("Duplicate Line  ⇧⌥↓") { editor?.duplicateLines() }
        }
        CommandMenu("Debug") {
            Button("Trace File") { app.workspace.map { ws in ws.debug.mode = .trace; withAnimation(Motion.panel) { ws.rightPanel = .debug }; ws.trace.start() } }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Next Step") { app.workspace?.trace.next() }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Previous Step") { app.workspace?.trace.previous() }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Divider()
            Button("Start or Continue") { app.workspace?.debug.startOrContinue() }.keyboardShortcut(Self.fn(NSF5FunctionKey), modifiers: [])
            Button("Debug File") { app.workspace?.debug.startOrContinue() }.keyboardShortcut("r", modifiers: [.command, .option])
            Button("Stop Debugging") { app.workspace?.debug.stop() }.keyboardShortcut(Self.fn(NSF5FunctionKey), modifiers: .shift)
            Button("Restart") { app.workspace?.debug.restart() }
            Divider()
            Button("Step Over") { app.workspace?.debug.session.stepOver() }.keyboardShortcut(Self.fn(NSF10FunctionKey), modifiers: [])
            Button("Step Into") { app.workspace?.debug.session.stepInto() }.keyboardShortcut(Self.fn(NSF11FunctionKey), modifiers: [])
            Button("Step Out") { app.workspace?.debug.session.stepOut() }.keyboardShortcut(Self.fn(NSF11FunctionKey), modifiers: .shift)
            Divider()
            Button("Toggle Breakpoint") { app.workspace?.debug.toggleBreakpointAtCaret() }.keyboardShortcut(Self.fn(NSF9FunctionKey), modifiers: [])
            Button("Remove All Breakpoints") { app.workspace?.debug.removeAllBreakpoints() }
            Divider()
            Button("Toggle Debug Panel") { togglePanel(.debug) }.keyboardShortcut("d", modifiers: [.command, .shift])
        }
        CommandMenu("Go") {
            Button("Command Palette…") { app.palette(.all) }.keyboardShortcut("k")
            Button("Command Palette ") { app.palette(.commands) }.keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Open File…") { app.palette(.files) }.keyboardShortcut("p")
            Button("Search in Project…") { app.workspace?.showSearch() }.keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Replace in Project…") { app.workspace.map { $0.search.showReplace = true; $0.showSearch() } }.keyboardShortcut("f", modifiers: [.command, .shift, .option])
            Button("Show Files") { app.workspace.map { ws in withAnimation(Motion.panel) { ws.showSidebar = true; ws.sidebarMode = .files } } }.keyboardShortcut("1", modifiers: [.command, .shift])
            Button("Go to Line…") { app.palette(.goToLine) }.keyboardShortcut("g", modifiers: .control)
            Divider()
            Button("Next Tab") { app.workspace?.selectTab(offset: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { app.workspace?.selectTab(offset: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
        }
        CommandGroup(after: .sidebar) {
            Button("Toggle Files") { app.workspace.map { ws in withAnimation(Motion.panel) { ws.showSidebar.toggle() } } }
                .keyboardShortcut("b")
            Button("Toggle Source Control") { togglePanel(.git) }.keyboardShortcut("g", modifiers: [.command, .shift])
            Button("Toggle Agent") { togglePanel(.agent) }.keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Show History") { app.workspace?.show(.history) }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Review Agent Changes") { app.workspace?.show(.agentChanges) }.keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Run File") { app.workspace?.runActive() }.keyboardShortcut("r")
            Button("Stop Running") { app.workspace?.terminal.stopRun() }.keyboardShortcut(".")
            Button("Toggle Terminal") { app.workspace?.toggleTerminal() }.keyboardShortcut("`", modifiers: .control)
            Button("New Terminal") { app.workspace?.newTerminal() }.keyboardShortcut("`", modifiers: [.control, .shift])
            Divider()
        }
    }

    private static func fn(_ key: Int) -> KeyEquivalent { KeyEquivalent(Character(UnicodeScalar(UInt16(key))!)) }

    /// The editor of the active tab, when the keyboard is in it.
    private var editor: KaimaraTextView? {
        guard let tv = app.workspace?.activeDocument?.controller?.textView, tv.window?.firstResponder === tv else { return nil }
        return tv
    }

    private func togglePanel(_ p: WorkspaceModel.RightPanel) {
        guard let ws = app.workspace else { return }
        withAnimation(Motion.panel) { ws.rightPanel = ws.rightPanel == p ? nil : p }
    }
}
