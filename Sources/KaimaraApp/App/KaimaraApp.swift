import AppKit
import Providers
import SwiftUI

@main
struct KaimaraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    /// Before anything reads a setting: what the app saved under its old name comes along.
    private static let adopted: Void = KaimaraProfile.adoptCairnData()
    @StateObject private var app = { _ = KaimaraApp.adopted; return AppModel.shared }()
    @StateObject private var theme = ThemeStore.shared

    var body: some Scene {
        // One window: every view shows the one shared workspace, and an
        // editor's text view can only live in one window. A WindowGroup let
        // macOS restore a second window, whose editor pane then stayed empty.
        Window("Kaimara", id: "main") {
            RootView()
                .environmentObject(app)
                .environmentObject(theme)
                .frame(minWidth: 640, minHeight: 420)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .commands { KaimaraCommands(app: app) }

        Settings {
            SettingsView()
                .environmentObject(app)
                .environmentObject(theme)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Running the bare executable (swift run) still gets a Dock icon and menu bar.
        NSApp.setActivationPolicy(.regular)
        // KAIMARA_APPEARANCE=light|dark forces an appearance (used for screenshots).
        switch ProcessInfo.processInfo.environment["KAIMARA_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            ThemeStore.shared.startObserving()
            NSApp.activate(ignoringOtherApps: true)
            LaunchProbe.windowReady()
            Bench.runIfRequested()
            // New releases of the languages Kaimara installed, about once a week (not during scripted runs).
            if ProcessInfo.processInfo.environment["KAIMARA_BENCH"] == nil {
                Toolchains.shared.weeklyCheck()
                Updates.shared.dailyCheck()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let ws = AppModel.shared.workspace, ws.documents.values.contains(where: \.isDirty) else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "You have unsaved changes."
            alert.addButton(withTitle: "Save All")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Discard")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                for d in ws.documents.values where d.isDirty { try? d.save() }
                return .terminateNow
            case .alertSecondButtonReturn: return .terminateCancel
            default: return .terminateNow
            }
        }
    }
}

/// Prints the time from process start to the first window on screen when
/// `KAIMARA_LAUNCH_PROBE=1` (used by Scripts/measure.sh).
enum LaunchProbe {
    @MainActor static func windowReady() {
        guard ProcessInfo.processInfo.environment["KAIMARA_LAUNCH_PROBE"] == "1" else { return }
        DispatchQueue.main.async {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
            sysctl(&mib, 4, &info, &size, nil, 0)
            let start = info.kp_proc.p_un.__p_starttime
            let started = Double(start.tv_sec) + Double(start.tv_usec) / 1e6
            let ms = (Date().timeIntervalSince1970 - started) * 1000
            let visible = NSApp.windows.contains { $0.isVisible }
            FileHandle.standardError.write(Data(String(format: "launch: first window %@ after %.0f ms\n", visible ? "visible" : "NOT visible", ms).utf8))
            for w in NSApp.windows where w.isVisible { FileHandle.standardError.write(Data("window: \(w.windowNumber)\n".utf8)) }
        }
    }
}

/// App-wide state: the open workspace and recent folders.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var workspace: WorkspaceModel?
    @Published var showPalette = false
    @Published var paletteMode: PaletteMode = .all
    @AppStorage("recentFolders") private var recentData = Data()
    @AppStorage("caretStyle") var caretStyleRaw = "smooth"
    @AppStorage("fontSize") var fontSize = 13.0

    enum PaletteMode { case all, files, commands, themes, goToLine }

    var recentFolders: [URL] {
        ((try? JSONDecoder().decode([String].self, from: recentData)) ?? []).map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private var keyMonitor: Any?

    private init() {
        // Which accounts are signed in (checked in the background).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { AccountsModel.shared.refresh() }
        // ⌃⇥ / ⌃⇧⇥ switch tabs from anywhere in the window, the terminal included
        // (menu key equivalents can't hold Tab with Control reliably).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard event.keyCode == 48, mods == [.control] || mods == [.control, .shift],
                  let ws = AppModel.shared.workspace else { return event }
            ws.selectTab(offset: mods.contains(.shift) ? -1 : 1)
            return nil
        }
        let env = ProcessInfo.processInfo.environment
        if let path = env["KAIMARA_OPEN"] {
            open(folder: URL(fileURLWithPath: path))
            // KAIMARA_FILES=a,b,c opens files in tabs (used by Scripts/measure.sh).
            for f in (env["KAIMARA_FILES"] ?? "").split(separator: ",") {
                workspace?.open(URL(fileURLWithPath: path).appendingPathComponent(String(f)))
            }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { open(folder: url) }
    }

    func open(folder: URL) {
        let ws = WorkspaceModel(root: folder)
        workspace?.shutdown()
        withAnimation(Motion.panel) { workspace = ws }
        var list = recentFolders.map(\.path).filter { $0 != folder.path }
        list.insert(folder.path, at: 0)
        recentData = (try? JSONEncoder().encode(Array(list.prefix(8)))) ?? Data()
    }

    func closeFolder() {
        workspace?.shutdown()
        withAnimation(Motion.panel) { workspace = nil }
    }

    func palette(_ mode: PaletteMode) {
        paletteMode = mode
        showPalette = true
    }
}

/// Motion tokens. Everything collapses to no animation under Reduce Motion.
enum Motion {
    static var reduce: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var panel: Animation? { reduce ? nil : .spring(response: 0.32, dampingFraction: 0.9) }
    static var quick: Animation? { reduce ? nil : .easeOut(duration: 0.15) }
    static var fade: Animation { reduce ? .linear(duration: 0.01) : .easeInOut(duration: 0.25) }
}
