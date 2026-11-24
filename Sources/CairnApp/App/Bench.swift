import AppKit
import GitKit

/// Self-driving measurements used by Scripts/measure.sh.
///
/// `CAIRN_BENCH=typing CAIRN_OPEN=<folder> CAIRN_FILE=<file>` opens the file,
/// posts 300 synthetic key-down events through the normal event queue (so
/// they travel NSApplication.sendEvent -> NSWindow -> keyDown like real typing),
/// prints the latency statistics from `LatencyProbe`, and quits.
@MainActor
enum Bench {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if env["CAIRN_BENCH"] == "history", let repo = env["CAIRN_REPO"] { history(repo); return }
        guard env["CAIRN_BENCH"] == "typing", let file = env["CAIRN_FILE"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard let ws = AppModel.shared.workspace else { print("bench: no workspace"); exit(1) }
            ws.open(URL(fileURLWithPath: file))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { typeKeys(count: 300) }
        }
    }

    private static func typeKeys(count: Int) {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible),
              let tv = window.firstResponder as? CairnTextView else {
            print("bench: editor not focused"); exit(1)
        }
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        let text = Array("let value = compute(42) // typing latency probe\n")
        var i = 0
        func next() {
            guard i < count else {
                LatencyProbe.shared.report()
                ws_cleanup(tv)
                NSApp.terminate(nil)
                return
            }
            let ch = String(text[i % text.count])
            let chars = ch == "\n" ? "\r" : ch
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: chars == "\r" ? 36 : 0) {
                NSApp.postEvent(e, atStart: false)
            }
            i += 1
            // ~25 keys per second, a fast typist.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: next)
        }
        next()
    }

    /// Times history pages (git log + lane layout) on a repository, e.g. a big bare clone.
    private static func history(_ repo: String) {
        let git = Git(root: URL(fileURLWithPath: repo))
        var layout = GraphLayout()
        var skip = 0
        for page in 0..<5 {
            let t0 = CFAbsoluteTimeGetCurrent()
            let commits = (try? git.history(HistoryQuery(), skip: skip, limit: HistoryModel.pageSize)) ?? []
            let t1 = CFAbsoluteTimeGetCurrent()
            layout.append(commits)
            let t2 = CFAbsoluteTimeGetCurrent()
            print(String(format: "history page %d: %d commits, git log %.0f ms, layout %.1f ms, open lanes %d",
                         page, commits.count, (t1 - t0) * 1000, (t2 - t1) * 1000, layout.openLaneCount))
            skip += commits.count
            if commits.isEmpty { break }
        }
        exit(0)
    }

    /// Leaves the benchmark file unmodified on disk (nothing is saved).
    private static func ws_cleanup(_ tv: CairnTextView) {
        tv.undoManager?.removeAllActions()
        AppModel.shared.workspace?.documents.values.forEach { $0.isDirty = false }
    }
}
