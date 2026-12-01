import AppKit
import EditorCore
import Agent
import SwiftTerm
import GitKit
import PDFKit
import PDFTone
import Typeset

/// Self-driving measurements used by Scripts/measure.sh.
///
/// `KAIMARA_BENCH=typing KAIMARA_OPEN=<folder> KAIMARA_FILE=<file>` opens the file,
/// posts 300 synthetic key-down events through the normal event queue (so
/// they travel NSApplication.sendEvent -> NSWindow -> keyDown like real typing),
/// prints the latency statistics from `LatencyProbe`, and quits.
@MainActor
enum Bench {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if env["KAIMARA_BENCH"] == "history", let repo = env["KAIMARA_REPO"] { history(repo); return }
        if env["KAIMARA_BENCH"] == "flows" { Task { await flows() }; return }
        if let spec = env["KAIMARA_PDF_RENDER"] { renderPDF(spec); return }
        if let shots = env["KAIMARA_SHOTS"] { Task { await screenshots(to: shots) }; return }
        guard env["KAIMARA_BENCH"] == "typing", let file = env["KAIMARA_FILE"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard let ws = AppModel.shared.workspace else { print("bench: no workspace"); exit(1) }
            ws.open(URL(fileURLWithPath: file))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { typeKeys(count: 300) }
        }
    }

    private static func typeKeys(count: Int) {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: \.isVisible)?.makeKeyAndOrderFront(nil)
        AppModel.shared.workspace?.activeDocument?.controller?.focus()
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible),
              let tv = window.firstResponder as? KaimaraTextView else {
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

    /// `KAIMARA_PDF_RENDER=in.pdf,out.png`: draws page 1 through TonedPDFPage
    /// with the Dusk tone map (no PDFView), to check re-toning in isolation.
    private static func renderPDF(_ spec: String) {
        let parts = spec.split(separator: ",").map(String.init)
        guard parts.count == 2, let doc = PDFDocument(url: URL(fileURLWithPath: parts[0])) else { exit(2) }
        let delegate = TonedDocumentDelegate()
        doc.delegate = delegate
        guard let page = doc.page(at: 0) else { exit(2) }
        TonedPDFPage.setTone(ToneMap(background: .init(0x1B / 255.0, 0x1F / 255.0, 0x27 / 255.0), text: .init(0.82, 0.84, 0.87)))
        let b = page.bounds(for: .mediaBox)
        let scale: CGFloat = 2
        let ctx = CGContext(data: nil, width: Int(b.width * scale), height: Int(b.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x: scale, y: scale)
        print("page class: \(type(of: page))")
        page.draw(with: .mediaBox, to: ctx)
        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: parts[1]))
        exit(0)
    }

    // MARK: End-to-end flows

    private static func wait(_ seconds: Double) async { try? await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }

    private static func waitUntil(_ timeout: Double = 10, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; await wait(0.1) }
        return cond()
    }

    private static func waitFor(_ timeout: Double = 10, _ cond: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if await cond() { return true }; await wait(0.1) }
        return await cond()
    }

    private static func post(_ text: String, to window: NSWindow) async {
        for ch in text {
            let c = ch == "\n" ? "\r" : String(ch)
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: c,
                                        charactersIgnoringModifiers: c, isARepeat: false, keyCode: c == "\r" ? 36 : 0) {
                NSApp.postEvent(e, atStart: false)
            }
            await wait(0.03)
        }
        await wait(0.3)
    }

    /// A single key press (with modifiers), posted like a real keyboard event.
    private static func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = [], to window: NSWindow) async {
        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: window.windowNumber, context: nil, characters: chars,
                                    charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
            NSApp.postEvent(e, atStart: false)
        }
        await wait(0.3)
    }

    /// `KAIMARA_BENCH=flows KAIMARA_OPEN=<scratch git repo>` drives the main flows
    /// through the app's own models and real key events, then prints PASS/FAIL
    /// per step and exits (non-zero on failure). Scripts/check-flows.sh sets up
    /// a throwaway repository for it.
    static func flows() async {

        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print((ok ? "PASS " : "FAIL ") + name)
            if !ok { failures += 1 }
        }
        await wait(1)
        guard let ws = AppModel.shared.workspace, let git = ws.git, let window = NSApp.windows.first(where: \.isVisible) else {
            print("FAIL no workspace/window"); exit(2)
        }
        let file = ws.root.appendingPathComponent("main.swift")
        let readme = ws.root.appendingPathComponent("README.md")
        let originalReadme = try? String(contentsOf: readme, encoding: .utf8)

        // Steps 12 and 13 drive no keys, so they also run alone
        // (KAIMARA_BENCH_ONLY=run-debug), which works with the screen locked.
        func runAndDebug() async {
            // 12. Run (⌘R): the file's program in the Run tab; unsaved edits are saved first; Stop ends it.
            let runURL = ws.root.appendingPathComponent("hello.sh").standardizedFileURL
            try? "echo \"sum $((40+1))\"\n".write(to: runURL, atomically: true, encoding: .utf8)
            ws.open(runURL)
            _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
            check("a source file can be run, a text file cannot",
                  ws.activeDocument.flatMap { ws.runRecipe(for: $0) }?.command == "sh 'hello.sh'" && ws.documents[readme.standardizedFileURL].flatMap { ws.runRecipe(for: $0) } == nil)
            if let c = ws.activeDocument?.controller, let r = (c.text as NSString).range(of: "40+1") as NSRange?, r.location != NSNotFound {
                c.textView.insertText("40+2", replacementRange: r)
            }
            ws.runActive()
            check("Run saves the file first", ws.activeDocument?.isDirty == false && (try? String(contentsOf: runURL, encoding: .utf8))?.contains("40+2") == true)
            check("its output shows in a Run tab", await waitUntil(15) { ws.terminal.runTab?.recentText().contains("sum 42") == true } && ws.terminal.visible && ws.terminal.active?.kind == .run)
            check("with the exit status after it", await waitUntil(5) { ws.terminal.runningFile == nil && ws.terminal.runTab?.recentText().contains("✓") == true })
            try? "echo started\nsleep 60\n".write(to: runURL, atomically: true, encoding: .utf8)
            _ = await waitUntil(3) { ws.activeDocument?.controller?.text.contains("sleep") == true }
            ws.runActive()
            check("a running program is shown as running", await waitUntil(15) { ws.terminal.runTab?.recentText().contains("started") == true } && ws.terminal.runningFile == runURL)
            ws.terminal.stopRun()
            check("Stop ends it", await waitUntil(5) { ws.terminal.runningFile == nil && ws.terminal.runTab?.recentText().contains("stopped") == true })
            check("the tab is named after the file", ws.terminal.runTab?.title == "hello.sh")

            // 13. Debug: a breakpoint from the ruler, the paused line, the stack and variables, a step, the end.
            let debug = ws.debug
            let cURL = ws.root.appendingPathComponent("sum.c").standardizedFileURL
            try? "#include <stdio.h>\nint main(void) {\n    int total = 0;\n    for (int i = 1; i <= 3; i++) {\n        total += i;\n    }\n    printf(\"total %d\\n\", total);\n    return 0;\n}\n"
                .write(to: cURL, atomically: true, encoding: .utf8)
            ws.open(cURL)
            _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
            let cEditor = ws.activeDocument?.controller
            check("a C file can be debugged, a text file cannot", debug.canDebugActive && DebugModel.kind(of: readme) == nil)
            cEditor?.onToggleBreakpoint?(7)
            check("a click in the ruler sets a breakpoint", debug.breakpoints[cURL] == [7] && cEditor?.breakpoints == [7])
            if let c = cEditor {   // a line added above moves it with its code
                c.textView.insertText("// sum\n", replacementRange: NSRange(location: 0, length: 0))
            }
            check("the breakpoint stays with its line when lines are added above", debug.breakpoints[cURL] == [8] && cEditor?.breakpoints == [8])
            debug.startOrContinue()
            check("Start builds the file and stops at the breakpoint", await waitUntil(60) { debug.session.isStopped && debug.location == .init(url: cURL, line: 8) })
            let marked = await waitUntil(3) { cEditor?.debugLine == 8 }
            check("the Debug panel opens, and the paused line is marked in the editor", ws.rightPanel == .debug && marked)
            check("the stack and the variables are shown", await waitUntil(5) {
                debug.session.frames.first?.name.contains("main") == true && debug.session.scopes.first?.children?.contains { $0.name == "total" && $0.value == "6" } == true })
            check("the values are shown beside the lines that mention them", await waitUntil(3) {
                cEditor?.inlineValues[8] == "total = 6" && cEditor?.inlineValues[4] == "total = 6" && cEditor?.inlineValues[9] == nil })
            debug.session.stepOver()
            check("a step moves to the next line", await waitUntil(10) { debug.session.isStopped && debug.location?.line == 9 && cEditor?.debugLine == 9 })
            check("the program's output is in the Debug tab", await waitUntil(5) { ws.terminal.debugTab?.recentText().contains("total 6") == true })
            debug.session.resume()
            check("Continue runs it to the end", await waitUntil(10) { debug.session.state == .ended && debug.location == nil && cEditor?.debugLine == nil && cEditor?.inlineValues.isEmpty == true })
            check("and the end is noted", await waitUntil(3) { ws.terminal.debugTab?.recentText().contains("✓ ended") == true })
            try? "int main(void) { return missing; }\n".write(to: cURL, atomically: true, encoding: .utf8)
            _ = await waitUntil(3) { cEditor?.text.contains("missing") == true }
            debug.startOrContinue()
            check("a build error is explained and nothing runs", await waitUntil(60) { debug.noteIsProblem && !debug.isActive } && ws.terminal.debugTab?.recentText().contains("error") == true)
            debug.removeAllBreakpoints()
            check("breakpoints can all be removed", debug.breakpoints.isEmpty && cEditor?.breakpoints.isEmpty == true)
            // The Input box feeds the program's keyboard, with breakpoints still working.
            try? "#include <stdio.h>\nint main(void) {\n    int a, b;\n    scanf(\"%d %d\", &a, &b);\n    printf(\"sum %d\\n\", a + b);\n    return 0;\n}\n".write(to: cURL, atomically: true, encoding: .utf8)
            _ = await waitUntil(3) { cEditor?.text.contains("scanf") == true }
            ws.trace.setInput("20 22\n", for: cURL)
            debug.toggleBreakpoint(cURL, line: 5)
            debug.startOrContinue()
            check("a debugged program reads the Input box and still stops at its breakpoint", await waitUntil(60) { debug.session.isStopped && debug.location?.line == 5 })
            check("having read the numbers", await waitUntil(5) { debug.session.scopes.first?.children?.contains { $0.name == "b" && $0.value == "22" } == true })
            debug.session.resume()
            check("and prints their sum", await waitUntil(10) { debug.session.state == .ended } && ws.terminal.debugTab?.recentText().contains("sum 42") == true)
            debug.removeAllBreakpoints()
            ws.trace.setInput("", for: cURL)
            // 13e. A file that cannot be read says so and the app stays responsive (it used to redraw without end).
            let gone = URL(fileURLWithPath: "/private/var/empty/kaimara-missing/source.c")
            ws.open(gone)
            check("a file that is not there is explained, not opened", await waitUntil(3) { ws.documents[gone.standardizedFileURL]?.loadError != nil })
            await wait(0.3)
            ws.open(cURL)
            check("and the editor carries on", await waitUntil(3) { ws.activeDocument?.url.standardizedFileURL == cURL })
            // 13d. With the Input box empty, lines are typed to the program while it runs.
            debug.startOrContinue()
            check("with no prepared input the program waits for the keyboard", await waitUntil(60) { debug.session.state == .running && debug.acceptsInput })
            debug.sendInput("30 12")
            check("a line typed in the panel reaches it", await waitUntil(10) { debug.session.state == .ended } && ws.terminal.debugTab?.recentText().contains("sum 42") == true)
            check("and the keyboard is put away when it ends", !debug.acceptsInput)
            // 13c. A breakpoint with a condition, and a watched expression.
            try? "#include <stdio.h>\nint main(void) {\n    int total = 0;\n    for (int i = 1; i <= 3; i++) {\n        total += i;\n    }\n    printf(\"total %d\\n\", total);\n    return 0;\n}\n"
                .write(to: cURL, atomically: true, encoding: .utf8)
            _ = await waitUntil(3) { cEditor?.text.contains("total += i") == true }
            debug.setCondition("i == 2", url: cURL, line: 5)
            check("a condition makes a breakpoint, marked as conditional", debug.breakpoints[cURL] == [5] && cEditor?.conditionalBreakpoints == [5])
            debug.addWatch("total * 10")
            debug.startOrContinue()
            check("the program stops only when the condition holds", await waitUntil(60) {
                debug.session.isStopped && debug.location?.line == 5 && debug.session.localValues["i"] == "2" })
            check("the watched expression has its value", await waitUntil(5) { debug.session.watchValues["total * 10"]?.value == "10" })
            check("and the line shows both values", await waitUntil(3) { cEditor?.inlineValues[5] == "total = 1   i = 2" })
            if let c = cEditor {   // a line added above: the condition moves with its breakpoint
                c.textView.insertText("// loop\n", replacementRange: NSRange(location: 0, length: 0))
            }
            check("the condition stays with its line", debug.conditions[cURL] == [6: "i == 2"] && cEditor?.conditionalBreakpoints == [6])
            try? ws.documents[cURL]?.save()   // so later steps can replace the file on disk
            debug.session.resume()
            check("and does not stop it again", await waitUntil(10) { debug.session.state == .ended } && ws.terminal.debugTab?.recentText().contains("total 6") == true)
            debug.removeWatch("total * 10")
            debug.removeAllBreakpoints()
            check("conditions go with their breakpoints", debug.conditions.isEmpty && debug.watches.isEmpty && cEditor?.conditionalBreakpoints.isEmpty == true)

            // 13b. Editing: comment, indent, move and duplicate lines, pairs, smart Return, bracket match; each one undo.
        let eURL = ws.root.appendingPathComponent("edit.py").standardizedFileURL
        try? "def f(x):\n    a = 1\n    b = 2\n".write(to: eURL, atomically: true, encoding: .utf8)
        ws.open(eURL)
        _ = await waitUntil(3) { ws.activeDocument?.url.standardizedFileURL == eURL && ws.activeDocument?.controller?.textView.window != nil }
        if let c = ws.activeDocument?.controller {
            let tv = c.textView
            tv.setSelectedRange(NSRange(location: 14, length: 0))   // in "a = 1"
            tv.toggleComment()
            check("⌘/ comments the line at its indentation", c.text == "def f(x):\n    # a = 1\n    b = 2\n")
            tv.toggleComment()
            check("and uncomments it", c.text == "def f(x):\n    a = 1\n    b = 2\n")
            tv.moveLines(up: false)
            check("a line moves down", c.text == "def f(x):\n    b = 2\n    a = 1\n")
            c.undo.undo()
            check("in one undo", c.text == "def f(x):\n    a = 1\n    b = 2\n")
            tv.duplicateLines()
            check("a line is duplicated", c.text == "def f(x):\n    a = 1\n    a = 1\n    b = 2\n")
            c.undo.undo()
            tv.setSelectedRange(NSRange(location: 10, length: 20))
            tv.insertTab(nil)
            check("Tab indents the selected lines", c.text == "def f(x):\n        a = 1\n        b = 2\n")
            tv.insertBacktab(nil)
            check("⇧Tab takes it back", c.text == "def f(x):\n    a = 1\n    b = 2\n")
            tv.setSelectedRange(NSRange(location: (c.text as NSString).length, length: 0))
            tv.insertText("    print", replacementRange: NSRange(location: NSNotFound, length: 0))
            tv.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
            check("typing ( closes it, the caret inside", c.text.hasSuffix("    print()") && tv.selectedRange().location == (c.text as NSString).length - 1)
            check("the bracket beside the caret and its partner are found", Editing.matchingBrackets(in: c.text as NSString, at: tv.selectedRange().location) != nil)
            tv.insertText(")", replacementRange: NSRange(location: NSNotFound, length: 0))
            check("typing ) steps over it", c.text.hasSuffix("    print()") && tv.selectedRange().location == (c.text as NSString).length)
            tv.deleteBackward(nil); tv.deleteBackward(nil)
            tv.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
            tv.deleteBackward(nil)
            check("Backspace in an empty pair takes both", c.text.hasSuffix("    print"))
            tv.setSelectedRange(NSRange(location: 9, length: 0))   // after "def f(x):"
            tv.insertNewline(nil)
            check("Return after a colon indents one step", c.text.hasPrefix("def f(x):\n    \n    a = 1") && tv.selectedRange().location == 14)
            ws.documents[eURL]?.isDirty = false
        } else { check("editing", false) }

        // 14. Trace: the whole run recorded, walked forwards and backwards, drawn as stack and heap.
        let trace = ws.trace
        let tURL = ws.root.appendingPathComponent("refs.py").standardizedFileURL
        try? "def grow(xs):\n    xs.append(len(xs))\n    return xs\n\nnums = [7]\nsame = grow(nums)\nprint(same)\n".write(to: tURL, atomically: true, encoding: .utf8)
        ws.open(tURL)
        _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
        let tEditor = ws.activeDocument?.controller
        check("a Python file can be traced, a text file cannot", trace.activeLanguage == .python)
        debug.mode = .trace
        ws.rightPanel = .debug
        trace.start()
        check("Trace records the run", await waitUntil(30) { trace.phase == .loaded } && trace.count >= 6 && trace.step == 0)
        check("the step's line is marked in the editor", await waitUntil(3) { tEditor?.debugLine == trace.currentLine && trace.currentLine != nil })
        let drawn = await waitUntil(5) { trace.web.ready }
        _ = await waitFor(5) { await (trace.web.evaluate("document.querySelectorAll('#stack .frame').length") as? Int ?? 0) >= 1 }
        check("the diagram draws the stack", drawn && trace.web.lastError == nil)
        tEditor?.onToggleBreakpoint?(2)
        check("a click beside a line jumps to where it runs", trace.currentLine == 2 && tEditor?.debugLine == 2 && debug.breakpoints[tURL] == nil)
        let inCall = await waitFor(5) {
            let frames = await trace.web.evaluate("document.querySelectorAll('#stack .frame').length") as? Int ?? 0
            let objects = await trace.web.evaluate("document.querySelectorAll('#heap .hobj').length") as? Int ?? 0
            let arrows = await trace.web.evaluate("document.querySelectorAll('#arrows path.a').length") as? Int ?? 0
            return frames == 2 && objects >= 1 && arrows >= 2
        }
        check("inside the call: two frames, the list on the heap, and arrows to it", inCall)
        let noteText = await trace.web.evaluate("document.getElementById('note').textContent") as? String ?? ""
        check("each step says what happened", !noteText.isEmpty)
        let before = trace.step
        trace.previous()
        check("a step back goes back", trace.step == before - 1)
        trace.go(to: trace.count - 1)
        let out = await waitFor(3) { await (trace.web.evaluate("document.getElementById('out').textContent") as? String) == "[7, 1]\n" }
        check("the last step shows the output", out)
        check("the ruler counts how often a line has run", tEditor?.lineRuns[2] == 1 && (tEditor?.lineRuns.values.reduce(0, +) ?? 0) == trace.count)
        if let c = tEditor, let r = (c.text as NSString).range(of: "[7]") as NSRange?, r.location != NSNotFound {
            c.textView.insertText("[7, 8]", replacementRange: r)
        }
        check("an edit marks the trace as out of date", trace.stale && tEditor?.debugLine == nil)
        check("and Live traces it again, on the same step", await waitUntil(30) { !trace.stale && trace.phase == .loaded } && trace.step == trace.count - 1)
        let out2 = await waitFor(3) { await (trace.web.evaluate("document.getElementById('out').textContent") as? String) == "[7, 8, 2]\n" }
        check("with the new result", out2)
        try? "int main(void) { return missing; }\n".write(to: cURL, atomically: true, encoding: .utf8)
        ws.open(cURL)
        _ = await waitUntil(3) { ws.activeDocument?.url.standardizedFileURL == cURL && cEditor?.text.contains("missing") == true }
        trace.start()
        check("a program that doesn't compile says why", await waitUntil(30) { if case .failed(let f) = trace.phase { return f.stage == "compile" && f.message.contains("sum.c") }; return false })
        try? "#include <stdio.h>\n#include <stdlib.h>\nint main(void) {\n    int *p = malloc(sizeof(int));\n    *p = 41;\n    *p += 1;\n    printf(\"%d\\n\", *p);\n    free(p);\n    return 0;\n}\n".write(to: cURL, atomically: true, encoding: .utf8)
        _ = await waitUntil(3) { cEditor?.text.contains("malloc") == true }
        trace.start()
        check("C is traced under LLDB", await waitUntil(60) { trace.phase == .loaded && trace.file == cURL } && trace.count >= 5)
        trace.go(to: trace.count - 1)
        let cOut = await waitFor(3) { await (trace.web.evaluate("document.getElementById('out').textContent") as? String) == "42\n" }
        check("to its output", cOut && trace.web.lastError == nil)
        debug.mode = .live
        check("in Live mode the trace's line mark is put away", cEditor?.debugLine == nil)
        trace.clear()

        if ProcessInfo.processInfo.environment["KAIMARA_BENCH_PYTHON"] == "1" {   // needs the network once, for debugpy
                let pyURL = ws.root.appendingPathComponent("walk.py").standardizedFileURL
                try? "def area(w, h):\n    a = w * h\n    return a\n\nshape = {\"w\": 3, \"h\": 4}\nprint(\"area\", area(shape[\"w\"], shape[\"h\"]))\n".write(to: pyURL, atomically: true, encoding: .utf8)
                ws.open(pyURL)
                _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
                debug.toggleBreakpoint(pyURL, line: 3)
                debug.startOrContinue()
                check("Python stops at a breakpoint inside a function", await waitUntil(180) { debug.session.isStopped && debug.location == .init(url: pyURL, line: 3) })
                check("with its locals", await waitUntil(5) { debug.session.scopes.first?.children?.contains { $0.name == "a" && $0.value == "12" } == true })
                check("and the caller in the stack", debug.session.frames.count >= 2)
                debug.session.resume()
                check("Python runs to the end with its output shown", await waitUntil(15) { debug.session.state == .ended } && ws.terminal.debugTab?.recentText().contains("area 12") == true)
                debug.removeAllBreakpoints()
                try? "name = input()\nprint(\"hello \" + name)\n".write(to: pyURL, atomically: true, encoding: .utf8)
                _ = await waitUntil(3) { ws.activeDocument?.controller?.text.contains("input()") == true }
                ws.trace.setInput("kaimara\n", for: pyURL)
                debug.startOrContinue()
                check("a debugged Python program reads the Input box", await waitUntil(60) { debug.session.state == .ended && ws.terminal.debugTab?.recentText().contains("hello kaimara") == true })
                ws.trace.setInput("", for: pyURL)
            }
        }
        // Languages (needs the network; KAIMARA_TOOLCHAINS should point at a scratch folder):
        // install one through Settings' model, see it listed, run a file with it, remove it.
        if ProcessInfo.processInfo.environment["KAIMARA_BENCH_ONLY"] == "languages" {
            let tools = Toolchains.shared
            await tools.refresh()
            check("nothing is installed in a fresh folder", tools.installedCount == 0)
            await tools.install("lua")
            check("Install downloads the language", tools.languages.first { $0.id == "lua" }?.version != nil && !tools.noteIsProblem)
            await tools.checkForUpdates()
            check("checking for new releases works and finds it current", tools.lastChecked != nil && tools.outdatedCount == 0 && !tools.noteIsProblem)
            let lua = ws.root.appendingPathComponent("hi.lua").standardizedFileURL
            try? "print(\"lua says \" .. 6 * 7)\n".write(to: lua, atomically: true, encoding: .utf8)
            ws.open(lua)
            _ = await waitUntil(3) { ws.activeDocument?.url.standardizedFileURL == lua }
            ws.runActive()
            check("Run uses the language Kaimara installed", await waitUntil(30) { ws.terminal.runTab?.recentText().contains("lua says 42") == true })
            if ProcessInfo.processInfo.environment["KAIMARA_SHOTS"] != nil {
                // The Settings… item of the app menu (⌘,).
                if let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }), let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                }
                await wait(2)
                if let w = NSApp.windows.first(where: { $0.isVisible && $0 !== window }) {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    p.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", ProcessInfo.processInfo.environment["KAIMARA_SHOTS"]! + "/settings-languages.png"]
                    try? p.run(); p.waitUntilExit()
                }
            }
            await tools.loadLines("lua")
            let lines = tools.languages.first { $0.id == "lua" }?.lines ?? []
            check("the language's release lines are offered, newest first", lines.count >= 3 && lines.first.map { VersionLines.version(tools.languages.first { $0.id == "lua" }?.version ?? "", isOn: $0) } == true)
            if lines.count >= 2 {
                await tools.keep("lua", on: lines[1])
                let now = tools.languages.first { $0.id == "lua" }
                print("  (lines \(lines), now \(now?.version ?? "-") on \(now?.line ?? "-"), note: \(tools.note ?? "-"))")
                check("it can be kept on an older line", now?.line == lines[1] && VersionLines.version(now?.version ?? "", isOn: lines[1]) && !tools.noteIsProblem)
                await tools.checkForUpdates()
                check("and is then not offered the newer line as an update", tools.outdatedCount == 0)
                await tools.keep("lua", on: nil)
                let back = tools.languages.first { $0.id == "lua" }
                check("or follow the newest again", back?.line == nil && VersionLines.version(back?.version ?? "", isOn: lines[0]) && !tools.noteIsProblem)
            }
            await tools.remove("lua")
            check("Remove takes it away again", tools.languages.first { $0.id == "lua" }?.version == nil && !tools.noteIsProblem)
            print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }
        if ProcessInfo.processInfo.environment["KAIMARA_BENCH_ONLY"] == "run-debug" {
            await runAndDebug()
            print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
            exit(failures == 0 ? 0 : 1)
        }

        // 1. Open, type, save.
        ws.open(file)
        // The editor joins the window a moment after the tab opens.
        _ = await waitUntil(5) { ws.activeDocument?.controller?.textView.window != nil }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        ws.activeDocument?.controller?.focus()
        await wait(0.3)
        check("editor focused", window.firstResponder is KaimaraTextView)
        await post("// typed in Kaimara\n", to: window)
        check("document dirty after typing", ws.activeDocument?.isDirty == true)
        ws.saveActive()
        let saved = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("save writes typed text", saved.hasPrefix("// typed in Kaimara\n"))
        check("clean after save", ws.activeDocument?.isDirty == false)

        // 2. Status, stage, commit.
        check("status shows the change", await waitUntil { ws.status.entries.contains { $0.path == "main.swift" } })
        ws.gitAction { try $0.stage(paths: ["main.swift"]) }
        check("stage", await waitUntil { ws.status.staged.contains { $0.path == "main.swift" } })
        ws.gitAction { try $0.commit(message: "Edit from Kaimara") }
        check("commit", await waitUntil { ws.status.entries.isEmpty })
        check("commit is HEAD", (try? git.trimmed(["log", "-1", "--format=%s"])) == "Edit from Kaimara")

        // 3. Offline agent turn: checkpoint, edit, review, then rewind.
        ws.open(readme)
        await wait(0.8)
        let agent = ws.agent
        agent.selectedID = "demo"
        let ctx = agent.currentContext()
        check("agent context names the open file and caret", ctx.activeFile == "README.md" && ctx.caretLine != nil && ctx.excerpt != nil)
        agent.send("Add a short note to the README")
        check("on the free plan the working turn carries one line, a tip", agent.sponsor?.kind == .tip && agent.sponsor?.text.isEmpty == false)
        let firstLine = agent.sponsor
        check("agent turn finishes", await waitUntil(20) { !agent.isRunning && agent.items.count > 1 })
        let hasReview = agent.items.contains { if case .review = $0.kind { return true }; return false }
        check("turn produced a review card", hasReview)
        check("turn created a checkpoint", await waitUntil { !agent.checkpoints.isEmpty })
        let edited = (try? String(contentsOf: readme, encoding: .utf8)) ?? ""
        check("agent edited README on disk", edited != originalReadme)
        check("open README reloaded in the editor", await waitUntil(5) { ws.documents[readme.standardizedFileURL]?.controller?.text == edited })
        check("user index untouched by checkpoint", ws.status.staged.isEmpty)
        let readmeEditor = ws.documents[readme.standardizedFileURL]?.controller
        check("editor shows the agent's change", await waitUntil(5) { readmeEditor?.agentChanges.hasChanges == true })
        check("review tab lists the file", agent.pendingFiles.contains { $0.file.path == "README.md" })
        if let change = agent.pendingHunks(path: "README.md").first {
            agent.revert(change)
            check("Revert from the editor restores README", await waitUntil(10) { (try? String(contentsOf: readme, encoding: .utf8)) == originalReadme })
            check("marks clear after revert", await waitUntil(5) { readmeEditor?.agentChanges.hasChanges == false })
        } else {
            check("Revert from the editor", false)
        }
        if let first = agent.checkpoints.min(by: { $0.number < $1.number }) {
            agent.rewind(to: first)
            check("rewind restores README", await waitUntil(10) { (try? String(contentsOf: readme, encoding: .utf8)) == originalReadme })
            check("rewind added a safety checkpoint", await waitUntil { agent.checkpoints.count >= 2 })
        } else {
            check("rewind", false)
        }
        check("no checkpoint refs in branches", ((try? git.run(["branch", "--list"])) ?? "").contains("kaimara") == false)

        // 4. Inline edit (⌘I) with the offline provider: prompt, streamed diff, reject, accept, undo.
        ws.open(file)
        _ = await waitUntil(5) { ws.activeDocument?.controller?.textView.window != nil }
        if let c = ws.activeDocument?.controller {
            let before = c.text
            let onDisk = try? String(contentsOf: file, encoding: .utf8)
            c.focus()
            _ = await waitUntil(3) { window.firstResponder === c.textView }
            c.textView.setSelectedRange(NSRange(location: 0, length: 0))
            await key(34, "i", .command, to: window)
            check("⌘I opens the inline bar", await waitUntil(3) { c.inline != nil })
            check("editor read-only during an inline edit", c.textView.isEditable == false)
            await post("say hello\n", to: window)
            check("inline reply arrives as a diff", await waitUntil(10) { c.inline?.model.phase == .reviewing })
            check("diff shows the proposal above the kept line",
                  c.text.hasPrefix("// Kaimara demo: say hello\n// typed in Kaimara\n"))
            check("diff counts +1 -0", c.inline?.model.added == 1 && c.inline?.model.removed == 0)
            ws.saveActive()
            check("save waits while a diff is shown", (try? String(contentsOf: file, encoding: .utf8)) == onDisk)
            await key(53, "\u{1b}", to: window)
            check("Esc rejects and restores the exact text", await waitUntil(3) { c.inline == nil } && c.text == before)
            check("editable after reject", c.textView.isEditable)

            await key(34, "i", .command, to: window)
            _ = await waitUntil(3) { c.inline != nil }
            await post("say hello\n", to: window)
            _ = await waitUntil(10) { c.inline?.model.phase == .reviewing }
            await key(36, "\r", .command, to: window)
            check("⌘⏎ accepts the proposal", await waitUntil(3) { c.inline == nil } && c.text == "// Kaimara demo: say hello\n" + before)
            check("document dirty after accept", ws.activeDocument?.isDirty == true)
            c.undo.undo()
            check("one undo reverts the whole inline edit", c.text == before)
        } else {
            check("inline edit", false)
        }

        // 5. Terminal: a shell you type into, its output in the agent's context,
        //    and approved agent commands running in the Agent tab.
        let term = ws.terminal
        ws.activeDocument?.controller?.focus()
        await key(50, "`", .control, to: window)
        check("⌃` opens the terminal with a shell", await waitUntil(5) { term.visible && term.active?.kind == .shell })
        check("terminal focused", await waitUntil(5) { term.isFocused })
        _ = await waitUntil(5) { !(term.active?.recentText().isEmpty ?? true) }   // the prompt
        await wait(0.5)
        await post("echo kaimara-$((40+2))\n", to: window)
        check("shell runs what is typed", await waitUntil(10) { term.active?.recentText().contains("kaimara-42") == true })
        check("context carries the terminal's last lines", agent.currentContext().terminal?.text.contains("kaimara-42") == true)
        agent.newConversation()
        agent.send("run echo from-agent; exit 3")
        check("the next prompt gets a new line", agent.sponsor != nil && agent.sponsor != firstLine)
        check("agent command waits for approval", await waitUntil(10) { agent.pendingApproval != nil })
        if let (req, answer) = agent.pendingApproval {
            check("approval shows the command", req.summary == "echo from-agent; exit 3")
            agent.pendingApproval = nil
            answer(true)
        }
        check("agent turn with a command finishes", await waitUntil(15) { !agent.isRunning })
        check("command ran in the Agent tab", term.agentTab?.recentText().contains("from-agent") == true)
        let toolOut: String? = agent.items.reversed().lazy.compactMap { item -> String? in
            if case .tool(let call, let out) = item.kind, call.name == "run_command" { return out?.content }
            return nil
        }.first
        check("model gets exit status and plain output", toolOut == "exit status: 3\noutput:\nfrom-agent\n")
        check("focus follows from the shell to the Agent tab", await waitUntil(3) { term.isFocused && term.active?.kind == .agent })
        PlanStore.shared.plan = .pro
        agent.send("run echo nope")
        check("on Pro there is no such line", agent.sponsor == nil)
        PlanStore.shared.plan = .free
        _ = await waitUntil(10) { agent.pendingApproval != nil }
        if let (_, answer) = agent.pendingApproval { agent.pendingApproval = nil; answer(false) }
        _ = await waitUntil(15) { !agent.isRunning }
        check("denied command does not run", term.agentTab?.recentText().contains("nope") == false)
        if let shell = term.tabs.first(where: { $0.kind == .shell }) { term.select(shell) }
        _ = await waitUntil(3) { term.isFocused }
        await key(50, "`", .control, to: window)
        check("⌃` again hides it and returns focus to the editor", await waitUntil(3) { !term.visible && window.firstResponder is KaimaraTextView })
        term.shutdown()

        // 6. Autocomplete with the offline provider: ghost text, type-through, Esc, Tab, undo, multi-line.
        Autocomplete.allowDemo = true
        Autocomplete.delay = 0.2
        agent.selectedID = "demo"
        ws.open(file)
        _ = await waitUntil(5) { ws.activeDocument?.controller?.textView.window != nil }
        if let c = ws.activeDocument?.controller, let doc = ws.activeDocument {
            c.focus()
            _ = await waitUntil(3) { window.firstResponder === c.textView }
            let firstLineEnd = NSMaxRange(c.lineIndex.range(ofLine: 1)!) - 1
            c.textView.setSelectedRange(NSRange(location: firstLineEnd, length: 0))
            await post("!", to: window)
            check("a pause at the end of a line shows a suggestion", await waitUntil(5) { c.autocomplete.isShowing })
            let typed = c.text
            check("the suggestion is not in the text", !typed.contains("suggested by the offline demo"))
            await post(" ", to: window)
            check("typing what it shows keeps it", c.autocomplete.isShowing && c.autocomplete.suggestion == " // suggested by the offline demo")
            let beforeEsc = c.text
            await key(53, "\u{1b}", to: window)
            check("Esc dismisses it", !c.autocomplete.isShowing && c.text == beforeEsc)
            await wait(0.6)
            check("no new suggestion until the text changes", !c.autocomplete.isShowing)
            await post("x", to: window)
            _ = await waitUntil(5) { c.autocomplete.isShowing }
            let beforeTab = c.text
            await key(48, "\t", to: window)
            check("Tab inserts it", c.text.components(separatedBy: "\n")[0].hasSuffix("x  // suggested by the offline demo") && !c.autocomplete.isShowing)
            c.undo.undo()
            check("one undo removes it", c.text == beforeTab)
            // A fresh line under code: a two-line suggestion in a gap under the caret's line.
            let end = NSMaxRange(c.lineIndex.range(ofLine: 1)!) - 1
            c.textView.setSelectedRange(NSRange(location: end, length: 0))
            await post("\n", to: window)
            check("multi-line suggestion", await waitUntil(5) { c.autocomplete.suggestion?.contains("\n") == true })
            let caret = c.textView.selectedRange().location
            let style = c.textView.textStorage?.attribute(.paragraphStyle, at: caret - 1 < 0 ? 0 : min(caret, c.textView.string.utf16.count - 1), effectiveRange: nil) as? NSParagraphStyle
            check("a gap opens under the line for the extra lines", (style?.paragraphSpacing ?? 0) > 0)
            await key(53, "\u{1b}", to: window)
            let after = c.textView.textStorage?.attribute(.paragraphStyle, at: min(caret, c.textView.string.utf16.count - 1), effectiveRange: nil) as? NSParagraphStyle
            check("the gap closes on Esc", (after?.paragraphSpacing ?? 1) == 0)
            doc.isDirty = false
        } else {
            check("autocomplete", false)
        }
        Autocomplete.allowDemo = false

        // 7. Files from the tree: a new file in a new folder, a rename the open tab follows; ⌃⇥ switches tabs.
        ws.beginNewItem(folder: false, in: ws.root)
        check("New File starts a name in the tree", ws.naming?.kind == .newFile)
        let err = ws.commitNaming("notes/todo.md")
        let created = ws.root.appendingPathComponent("notes/todo.md")
        check("typing a path creates the folder and file", err == nil && FileManager.default.fileExists(atPath: created.path))
        check("the new file opens in a tab", ws.activeContent == .document(created.standardizedFileURL))
        check("the tree shows it", ws.rootNode.children?.first { $0.name == "notes" }?.children?.contains { $0.name == "todo.md" } == true)
        // A file written from outside the app (the agent's CLI, a terminal) appears on its own.
        let outside = ws.root.appendingPathComponent("from-outside.txt")
        try? "x\n".write(to: outside, atomically: true, encoding: .utf8)
        check("a file created outside appears in the tree", await waitUntil(5) { ws.rootNode.children?.contains { $0.name == "from-outside.txt" } == true })
        try? FileManager.default.removeItem(at: outside)
        check("and goes when it is deleted", await waitUntil(5) { ws.rootNode.children?.contains { $0.name == "from-outside.txt" } == false })
        check("an existing name is refused", { ws.beginNewItem(folder: false, in: ws.root); defer { ws.cancelNaming() }; return ws.commitNaming("README.md") != nil }())
        ws.beginRename(created)
        _ = ws.commitNaming("done.md")
        let renamed = ws.root.appendingPathComponent("notes/done.md").standardizedFileURL
        check("rename moves the file and the tab follows", FileManager.default.fileExists(atPath: renamed.path)
              && !FileManager.default.fileExists(atPath: created.path) && ws.activeContent == .document(renamed))
        let before = ws.activeTab
        await key(48, "\t", .control, to: window)
        check("⌃⇥ goes to the next tab", ws.activeTab != before)
        await key(48, "\t", [.control, .shift], to: window)
        check("⌃⇧⇥ comes back", ws.activeTab == before)
        try? FileManager.default.removeItem(at: ws.root.appendingPathComponent("notes"))

        // 8. Export: Markdown to PDF and HTML; LaTeX built, previewed, its errors located, exported.
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-export-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        ws.open(readme)
        _ = await waitUntil(5) { ws.activeDocument?.controller != nil }
        check("Markdown offers PDF and HTML export", ws.exportFormats == [.pdf, .html])
        if let md = ws.activeDocument {
            let pdfURL = outDir.appendingPathComponent("readme.pdf"), htmlURL = outDir.appendingPathComponent("readme.html")
            let pdfOK: Bool = await { do { try await ws.export(md, as: .pdf, to: pdfURL); return true } catch { return false } }()
            check("Markdown exports to PDF", pdfOK && (PDFDocument(url: pdfURL)?.string?.contains("Demo") ?? false))
            let htmlOK: Bool = await { do { try await ws.export(md, as: .html, to: htmlURL); return true } catch { return false } }()
            check("Markdown exports to HTML", htmlOK && ((try? String(contentsOf: htmlURL, encoding: .utf8))?.contains("<h1>Demo</h1>") ?? false))
        }
        ws.open(file)
        _ = await waitUntil(5) { ws.activeDocument?.controller != nil }
        check("no Export for code files", ws.exportFormats.isEmpty)
        let texURL = ws.root.appendingPathComponent("paper.tex")
        try? "\\documentclass{article}\n\\begin{document}\nHello from Kaimara, $e^{i\\pi}+1=0$.\n\\end{document}\n".write(to: texURL, atomically: true, encoding: .utf8)
        ws.open(texURL)
        _ = await waitUntil(5) { ws.activeDocument?.controller != nil }
        if let tex = ws.activeDocument, tex.isLaTeX, let tc = tex.controller {
            check("LaTeX offers PDF export", ws.exportFormats == [.pdf])
            if TeX.findEngine() != nil {
                check("LaTeX builds a preview", await waitUntil(60) { tex.latex.state == .built && tex.latex.pdf != nil })
                tc.textView.setSelectedRange(NSRange(location: (tc.text as NSString).range(of: "Hello").location, length: 0))
                tc.textView.insertText("\\nosuchcommand ", replacementRange: tc.textView.selectedRange())
                _ = await tex.latex.build()
                check("a LaTeX error is reported on its line", tex.latex.state == .failed && tex.latex.issues.contains { $0.line == 3 })
                tc.undo.undo()
                let texPDF = outDir.appendingPathComponent("paper.pdf")
                let ok: Bool = await { do { try await ws.export(tex, as: .pdf, to: texPDF); return true } catch { return false } }()
                check("LaTeX exports to PDF", ok && (PDFDocument(url: texPDF)?.string?.contains("Hello from Kaimara") ?? false))
                check("nothing built next to the source", !FileManager.default.fileExists(atPath: ws.root.appendingPathComponent("paper.pdf").path))
            }
            tex.isDirty = false
        } else {
            check("LaTeX opens as LaTeX", false)
        }
        try? FileManager.default.removeItem(at: outDir)

        // 9. Agent like the editor extensions: slash commands, Plan mode, @-mentions, ⌘L.
        agent.newConversation()
        agent.selectedID = "demo"
        agent.send("/plan")
        check("/plan switches to Plan mode", agent.mode == .plan && agent.items.isEmpty)
        let checkpointsBefore = agent.checkpoints.count
        let readmeBefore = try? String(contentsOf: readme, encoding: .utf8)
        agent.send("Add a short note to the README")
        _ = await waitUntil(20) { !agent.isRunning && agent.items.count > 1 }
        let planText = agent.items.compactMap { if case .assistant(let t) = $0.kind { return t }; return nil }.joined()
        check("Plan mode answers with a plan", planText.contains("## Plan for README.md"))
        check("Plan mode changes nothing and makes no checkpoint",
              (try? String(contentsOf: readme, encoding: .utf8)) == readmeBefore && agent.checkpoints.count == checkpointsBefore)
        check("a plan offers to be implemented", agent.lastTurnMode == .plan)
        agent.send("/agent")
        check("/agent switches back", agent.mode == .agent)
        ws.open(file)
        _ = await waitUntil(5) { ws.activeDocument?.controller != nil }
        if let c = ws.activeDocument?.controller {
            c.textView.setSelectedRange(NSRange(location: 0, length: (c.text as NSString).length))
            agent.draft = ""
            agent.addSelectionToChat()
            check("⌘L puts the selection in the prompt as a mention", agent.draft.hasPrefix("@main.swift:1-") && ws.rightPanel == .agent)
        }
        var mentionCtx = EditorContext()
        mentionCtx.attachments = Mentions.attachments(for: Mentions.parse("see @README.md"), in: Agent.Workspace(root: ws.root))
        check("an @-mention attaches the file", mentionCtx.rendered().contains("<file path=\"README.md\">"))
        await wait(0.3)
        window.makeFirstResponder(nil)
        agent.draft = ""
        agent.newConversation()

        // 10. Search in the project (⇧⌘F).
        ws.showSearch()
        check("⇧⌘F shows Search in the sidebar", ws.showSidebar && ws.sidebarMode == .search)
        await wait(0.5)
        window.makeFirstResponder(nil)   // queries below are set directly, not typed
        ws.search.query = "hello"
        check("search finds the line", await waitUntil(5) { ws.search.groups.contains { $0.path == "main.swift" && $0.hits.contains { $0.text.contains("hello") } } })
        ws.search.regex = true
        ws.search.query = "pri+nt\\("
        check("regex search", await waitUntil(5) { ws.search.total > 0 && ws.search.error == nil })
        ws.search.query = "(("
        check("a bad regex says so", await waitUntil(5) { ws.search.error != nil })
        ws.search.regex = false
        ws.search.wholeWord = true
        ws.search.query = "hell"
        _ = await waitUntil(5) { !ws.search.searching }
        check("whole word skips a longer word", !ws.search.groups.contains { $0.path == "main.swift" })
        ws.search.wholeWord = false
        ws.search.include = "*.md"
        _ = await waitUntil(5) { !ws.search.searching }
        check("files to include narrow it", !ws.search.groups.contains { $0.path == "main.swift" })
        ws.search.include = ""
        ws.search.query = "hello"
        _ = await waitUntil(5) { !ws.search.searching && !ws.search.groups.isEmpty }
        if let hit = ws.search.groups.first(where: { $0.path == "main.swift" })?.hits.first {
            ws.openSearchHit(hit)
            let picked = await waitUntil(3) {
                guard let c = ws.activeDocument?.controller, ws.activeDocument?.url.lastPathComponent == "main.swift" else { return false }
                return (c.text as NSString).substring(with: c.textView.selectedRange()).lowercased() == "hello"
            }
            check("a result opens the file with the match selected", picked)
        } else {
            check("a result opens the file with the match selected", false)
        }
        // Replace: on disk for a closed file, through the editor (undoable) for an open one.
        let repURL = ws.root.appendingPathComponent("replace-me.txt")
        try? "alpha beta alpha\n".write(to: repURL, atomically: true, encoding: .utf8)
        ws.search.showReplace = true
        ws.search.replacement = "omega"
        ws.search.query = "alpha"
        _ = await waitUntil(5) { !ws.search.searching && ws.search.groups.contains { $0.path == "replace-me.txt" } }
        ws.replaceSearchResults(path: "replace-me.txt")
        check("replace writes a closed file", (try? String(contentsOf: repURL, encoding: .utf8)) == "omega beta omega\n")
        ws.open(repURL)
        _ = await waitUntil(3) { ws.activeDocument?.controller != nil }
        ws.search.query = "beta"
        ws.search.replacement = "gamma"
        _ = await waitUntil(5) { !ws.search.searching && ws.search.groups.contains { $0.path == "replace-me.txt" } }
        ws.replaceSearchResults(path: "replace-me.txt")
        let repDoc = ws.activeDocument
        check("replace edits an open file, unsaved", repDoc?.controller?.text == "omega gamma omega\n" && repDoc?.isDirty == true)
        repDoc?.controller?.textView.undoManager?.undo()
        check("one undo takes it back", repDoc?.controller?.text == "omega beta omega\n")
        repDoc?.isDirty = false
        if let t = ws.tabs.first(where: { $0.content == .document(repURL.standardizedFileURL) }) { ws.close(t.id) }
        try? FileManager.default.removeItem(at: repURL)
        ws.search.showReplace = false
        ws.search.replacement = ""
        ws.search.query = ""
        ws.sidebarMode = .files

        // 10b. Find in the file (⌘F): every match highlighted, next, replace, undo.
        let findURL = ws.root.appendingPathComponent("find-me.txt")
        try? "one two one\ntwo one\n".write(to: findURL, atomically: true, encoding: .utf8)
        ws.open(findURL)
        _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
        let findDoc = ws.activeDocument
        let fc = findDoc?.controller
        fc?.textView.setSelectedRange(NSRange(location: 0, length: 0))
        ws.showFind()
        await wait(0.3)
        window.makeFirstResponder(nil)
        ws.find.query = "one"
        check("⌘F finds every match in the file", ws.find.visible && ws.find.matches.count == 3 && ws.find.current == 0)
        check("the matches are highlighted in the text", fc?.findHighlights.count == 3 && fc?.findCurrent == NSRange(location: 0, length: 3))
        ws.find.next()
        check("next moves to the second match", fc?.textView.selectedRange() == NSRange(location: 8, length: 3) && ws.find.current == 1)
        ws.find.previous()
        ws.find.previous()
        check("previous wraps to the last match", ws.find.current == 2)
        ws.find.wholeWord = true
        ws.find.query = "on"
        check("whole word finds none for a part of a word", ws.find.matches.isEmpty && ws.find.summary == "No results")
        ws.find.wholeWord = false
        ws.find.query = "one"
        ws.find.replacement = "1"
        ws.find.replaceAll()
        check("replace all in the file", fc?.text == "1 two 1\ntwo 1\n" && ws.find.matches.isEmpty)
        fc?.textView.undoManager?.undo()
        _ = await waitUntil(2) { ws.find.matches.count == 3 }
        check("one undo restores it and the highlights", fc?.text == "one two one\ntwo one\n" && fc?.findHighlights.count == 3)
        ws.find.close()
        check("closing the bar clears the highlights", fc?.findHighlights.isEmpty == true)
        ws.showSearch()
        await wait(0.3)
        window.makeFirstResponder(nil)
        ws.search.query = "two"
        _ = await waitUntil(5) { !ws.search.searching && !ws.search.groups.isEmpty }
        check("project search highlights its matches in the open file", await waitUntil(2) { fc?.findHighlights.count == 2 })
        ws.search.query = ""
        ws.sidebarMode = .files
        _ = await waitUntil(2) { fc?.findHighlights.isEmpty == true }
        findDoc?.isDirty = false
        if let t = ws.tabs.first(where: { $0.content == .document(findURL.standardizedFileURL) }) { ws.close(t.id) }
        try? FileManager.default.removeItem(at: findURL)

        // 11. Conversations are saved after each turn and can be resumed.
        let convStore = ConversationStore(project: ws.root)
        agent.newConversation()
        agent.mode = .ask
        agent.send("Explain the README")
        _ = await waitUntil(20) { !agent.isRunning && agent.items.count > 1 }
        _ = await waitUntil(5) { agent.savedConversations.contains { $0.title == "Explain the README" } }
        let savedConv = agent.savedConversations.first { $0.title == "Explain the README" }
        check("a conversation is saved after its turn", savedConv != nil)
        let shown = agent.items.count
        agent.newConversation()
        check("New Conversation clears the panel", agent.items.isEmpty)
        if let savedConv { agent.resume(savedConv.id) }
        check("resuming brings the conversation back", agent.items.count == shown && {
            if case .user(let t)? = agent.items.first?.kind { return t == "Explain the README" }; return false }())
        agent.mode = .agent
        agent.newConversation()
        try? FileManager.default.removeItem(at: convStore.directory)

        // 11b. Updates: a newer version in the feed is offered, can be skipped, and the running one is called the newest.
        let feedFile = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-updates-\(getpid()).json")
        try? #"{"version": "99.0", "url": "https://example.com/Kaimara-99.0.dmg", "notes": ["Something new", "Something fixed"]}"#
            .write(to: feedFile, atomically: true, encoding: .utf8)
        setenv("KAIMARA_UPDATE_FEED", feedFile.absoluteString, 1)
        let updates = Updates.shared
        await updates.check(manual: true)
        check("a newer version on the site is offered with its notes", updates.available?.version == "99.0" && updates.available?.notes.count == 2)
        updates.skip()
        check("a skipped version is put away", updates.available == nil)
        await updates.check(manual: false)
        check("and the daily look does not bring it back", updates.available == nil)
        await updates.check(manual: true)
        check("asking by hand does", updates.available?.version == "99.0")
        try? "{\"version\": \"\(Updates.current)\", \"url\": \"https://example.com/Kaimara.dmg\"}".write(to: feedFile, atomically: true, encoding: .utf8)
        await updates.check(manual: true)
        check("the running version is called the newest", updates.available == nil && updates.note?.contains("newest") == true)
        try? "not a feed".write(to: feedFile, atomically: true, encoding: .utf8)
        await updates.check(manual: true)
        check("a feed that cannot be read is said plainly", updates.available == nil && updates.noteIsProblem)
        unsetenv("KAIMARA_UPDATE_FEED")
        try? FileManager.default.removeItem(at: feedFile)
        for key in ["updates.skipped", "updates.lastChecked"] { UserDefaults.standard.removeObject(forKey: key) }

        await runAndDebug()

        print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
        for d in ws.documents.values { d.isDirty = false }
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Screenshots

    /// `KAIMARA_SHOTS=<dir>`: captures the window in a few states with
    /// `screencapture -l` (window only, nothing else on screen).
    static func screenshots(to dir: String) async {
        let env = ProcessInfo.processInfo.environment
        let tag = env["KAIMARA_SHOT_TAG"] ?? "light"
        let size = NSSize(width: 1280, height: 800)
        func shot(_ name: String) async {
            await wait(1.2)
            guard let w = NSApp.windows.first(where: \.isVisible) else { return }
            // The window can still be resized after launch (frame restoration);
            // a capture taken mid-resize shows an empty editor. Settle first.
            if w.frame.size != size {
                w.setFrame(NSRect(origin: w.frame.origin, size: size), display: true)
                _ = await waitUntil(3) { w.frame.size == size }
                await wait(0.8)
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", "\(dir)/\(name)-\(tag).png"]
            try? p.run(); p.waitUntilExit()
        }
        NSApp.windows.first(where: \.isVisible)?.setFrame(NSRect(origin: NSPoint(x: 80, y: 80), size: size), display: true)
        guard let ws = AppModel.shared.workspace else { await shot("welcome"); exit(0) }
        if env["KAIMARA_SHOT_ONLY"] == "updates" {
            // A newer version on offer: the status bar's word and Settings › Updates.
            let feedFile = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-updates-\(getpid()).json")
            try? #"{"version": "0.2", "url": "https://example.com/Kaimara-0.2.dmg", "notes": ["Live debugging for Go", "Trace remembers where you were", "Smaller fixes"]}"#
                .write(to: feedFile, atomically: true, encoding: .utf8)
            setenv("KAIMARA_UPDATE_FEED", feedFile.absoluteString, 1)
            await Updates.shared.check(manual: true)
            await shot("update-chip")
            Updates.showSettings()
            await wait(2)
            if let main = NSApp.windows.first(where: \.isVisible), let w = NSApp.windows.first(where: { $0.isVisible && $0 !== main && $0.frame.width < 700 }) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                p.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", "\(dir)/update-settings-\(tag).png"]
                try? p.run(); p.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: feedFile)
            for key in ["updates.skipped", "updates.lastChecked"] { UserDefaults.standard.removeObject(forKey: key) }
            exit(0)
        }
        if env["KAIMARA_SHOT_ONLY"] == "agent" {
            // The working status with the free plan's line under it.
            ws.rightPanel = .agent
            ws.agent.selectedID = "demo"
            await wait(0.5)
            ws.agent.send("Add a short note to the README")
            await wait(0.15)
            await shot("agent-working")
            _ = await waitUntil(20) { !ws.agent.isRunning }
            await shot("agent-done")
            exit(0)
        }
        // The frames of a short film: the window at each beat, numbered, with a manifest saying
        // how long each is held and what is written under it. Scripts/make-clip.swift turns
        // them into a video.
        var beats: [[String: Any]] = []
        var n = 0
        func frame(hold: Double, caption: String) async {
            guard let w = NSApp.windows.first(where: \.isVisible) else { return }
            n += 1
            let name = String(format: "frame-%04d.png", n)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l", "\(w.windowNumber)", "\(dir)/\(name)"]
            try? p.run(); p.waitUntilExit()
            beats.append(["file": name, "hold": hold, "caption": caption])
        }
        func writeBeats() {
            if let data = try? JSONSerialization.data(withJSONObject: beats, options: [.prettyPrinted]) {
                try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("beats.json"))
            }
        }
        if env["KAIMARA_SHOT_ONLY"] == "clip-run" {
            // Run: a language this Mac does not have, installed on the first Run, then a compiled one.
            // KAIMARA_TOOLCHAINS must point at an empty scratch folder (the install is real).
            let lua = ws.root.appendingPathComponent("primes.lua").standardizedFileURL
            try? "-- The primes below a limit.\nlocal function primes(limit)\n    local found = {}\n    for n = 2, limit do\n        local prime = true\n        for _, p in ipairs(found) do\n            if p * p > n then break end\n            if n % p == 0 then prime = false; break end\n        end\n        if prime then found[#found + 1] = n end\n    end\n    return found\nend\n\nprint(table.concat(primes(60), \" \"))\n".write(to: lua, atomically: true, encoding: .utf8)
            ws.open(lua)
            _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
            if let w = NSApp.windows.first(where: \.isVisible), w.frame.size != size {
                w.setFrame(NSRect(origin: w.frame.origin, size: size), display: true)
            }
            await wait(1.5)
            await frame(hold: 2.2, caption: "A Lua script, on a Mac that has no Lua.")
            ws.runActive()
            _ = await waitUntil(30) { ws.missingTool != nil }
            await wait(0.8)
            await frame(hold: 2.6, caption: "Press Run. Kaimara sees what is missing and offers to fetch it.")
            ws.installMissingTool()
            // The install as it scrolls by: a frame every so often, thinned to a handful afterwards.
            let before = beats.count
            let started = Date()
            while Date().timeIntervalSince(started) < 600 {
                await wait(1.5)
                if ws.terminal.runTab?.recentText().contains("2 3 5 7") == true { break }
                await frame(hold: 0.7, caption: "One click. It goes into Kaimara's own folder: no Homebrew, no setup.")
            }
            let during = Array(beats[before...])
            if during.count > 7 {
                beats.removeSubrange(before...)
                for i in 0..<7 { beats.append(during[i * (during.count - 1) / 6]) }
            }
            _ = await waitUntil(5) { ws.terminal.runningFile == nil }
            await wait(0.8)
            await frame(hold: 3.0, caption: "Then your program runs.")
            let cpp = ws.root.appendingPathComponent("stats.cpp").standardizedFileURL
            try? "#include <iostream>\n#include <numeric>\n#include <vector>\n\nint main() {\n    std::vector<int> laps = {62, 58, 61, 57, 60};\n    int total = std::accumulate(laps.begin(), laps.end(), 0);\n    std::cout << \"laps    \" << laps.size() << \"\\n\";\n    std::cout << \"total   \" << total << \" s\\n\";\n    std::cout << \"average \" << total / double(laps.size()) << \" s\\n\";\n    return 0;\n}\n".write(to: cpp, atomically: true, encoding: .utf8)
            ws.open(cpp)
            _ = await waitUntil(3) { ws.activeDocument?.url.standardizedFileURL == cpp }
            await wait(1.2)
            await frame(hold: 2.0, caption: "Compiled languages too. Nothing to configure.")
            ws.runActive()
            _ = await waitUntil(60) { ws.terminal.runTab?.recentText().contains("average") == true && ws.terminal.runningFile == nil }
            await wait(0.8)
            await frame(hold: 3.2, caption: "⌘R builds it and runs it, right under your code.")
            writeBeats()
            exit(0)
        }
        if env["KAIMARA_SHOT_ONLY"] == "clip-debug" {
            // The Live debugger finding a real mistake: a loop that starts one too late.
            let c = ws.root.appendingPathComponent("average.c").standardizedFileURL
            try? "#include <stdio.h>\n\ndouble average(const int *scores, int count) {\n    int total = 0;\n    for (int i = 1; i < count; i++) {\n        total += scores[i];\n    }\n    return (double)total / count;\n}\n\nint main(void) {\n    int scores[] = {72, 85, 91, 64};\n    printf(\"average %.1f\\n\", average(scores, 4));\n    return 0;\n}\n".write(to: c, atomically: true, encoding: .utf8)
            ws.open(c)
            _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
            if let w = NSApp.windows.first(where: \.isVisible), w.frame.size != size {
                w.setFrame(NSRect(origin: w.frame.origin, size: size), display: true)
            }
            // Wider than the other films: the Debug panel takes a third of the window.
            let wide = NSSize(width: 1440, height: 820)
            if let w = NSApp.windows.first(where: \.isVisible) {
                w.setFrame(NSRect(origin: w.frame.origin, size: wide), display: true)
                _ = await waitUntil(3) { w.frame.size == wide }
            }
            let debug = ws.debug
            debug.removeAllBreakpoints()
            for w in debug.watches { debug.removeWatch(w) }
            await wait(1.2)
            ws.runActive()
            _ = await waitUntil(60) { ws.terminal.runTab?.recentText().contains("average") == true && ws.terminal.runningFile == nil }
            await wait(0.8)
            await frame(hold: 3.0, caption: "Four scores. The average should be 78, and it says 60.")
            debug.mode = .live
            ws.rightPanel = .debug
            debug.toggleBreakpoint(c, line: 6)
            await wait(1.0)
            await frame(hold: 2.4, caption: "Click beside a line to stop there.")
            debug.startOrContinue()
            _ = await waitUntil(120) { debug.session.isStopped && debug.location?.line == 6 }
            await wait(1.0)
            await frame(hold: 3.2, caption: "Start. The program pauses, with its values written beside the code.")
            debug.addWatch("scores[i]")
            _ = await waitUntil(5) { debug.session.watchValues["scores[i]"] != nil }
            await wait(0.8)
            await frame(hold: 2.6, caption: "Watch any expression.")
            for _ in 0..<4 {
                let line = debug.location?.line
                debug.session.stepOver()
                _ = await waitUntil(10) { debug.session.isStopped && debug.location?.line != line }
                await wait(0.7)
                await frame(hold: 1.1, caption: "Step, and see each one change.")
            }
            debug.setCondition("i == 3", url: c, line: 6)
            await wait(0.8)
            await frame(hold: 2.2, caption: "Or give the breakpoint a condition.")
            debug.session.resume()
            _ = await waitUntil(20) { debug.session.isStopped && debug.session.localValues["i"] == "3" }
            await wait(0.9)
            await frame(hold: 2.8, caption: "It stops only when that is true. And i never was 0: the first score is skipped.")
            debug.stop()
            _ = await waitUntil(10) { !debug.session.isStopped }
            debug.removeAllBreakpoints()
            debug.removeWatch("scores[i]")
            if let e = ws.activeDocument?.controller {
                let r = (e.text as NSString).range(of: "int i = 1")
                if r.location != NSNotFound { e.textView.insertText("int i = 0", replacementRange: r) }
            }
            await wait(0.9)
            await frame(hold: 2.0, caption: "One character to fix.")
            ws.runActive()
            _ = await waitUntil(60) { ws.terminal.runTab?.recentText().contains("78.0") == true && ws.terminal.runningFile == nil }
            await wait(0.8)
            await frame(hold: 3.2, caption: "78. Found by looking, not guessing.")
            writeBeats()
            exit(0)
        }
        if env["KAIMARA_SHOT_ONLY"] == "clip-trace" {
            let py = ws.root.appendingPathComponent("linked.py").standardizedFileURL
            try? "class Node:\n    def __init__(self, value):\n        self.value = value\n        self.next = None\n\ndef push(head, value):\n    node = Node(value)\n    node.next = head\n    return node\n\nhead = None\nfor n in [3, 1, 4]:\n    head = push(head, n)\n\nalias = head\nalias.value = 99\nprint(head.value)\n".write(to: py, atomically: true, encoding: .utf8)
            ws.open(py)
            _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
            if let w = NSApp.windows.first(where: \.isVisible), w.frame.size != size {
                w.setFrame(NSRect(origin: w.frame.origin, size: size), display: true)
            }
            await wait(1.5)
            await frame(hold: 1.8, caption: "A small program. What does it really do?")
            ws.debug.mode = .trace
            ws.rightPanel = .debug
            await wait(1.0)
            await frame(hold: 1.4, caption: "Press Trace.")
            ws.trace.start()
            _ = await waitUntil(30) { ws.trace.phase == .loaded }
            await wait(0.9)
            let trace = ws.trace
            let last = trace.count - 1
            for i in 0...last {
                trace.go(to: i)
                await wait(0.55)
                let caption = i < 4 ? "Kaimara runs it and records every step."
                    : i < last * 2 / 5 ? "Each line as it runs, with the stack beside it."
                    : i < last * 4 / 5 ? "Objects on the heap, and what points at what."
                    : "Two names, one object: the change shows in both."
                await frame(hold: i == last ? 2.0 : (i < 4 ? 0.5 : 0.62), caption: caption)
            }
            for i in stride(from: last - 1, through: max(0, last - 7), by: -1) {
                trace.go(to: i)
                await wait(0.45)
                await frame(hold: i == max(0, last - 7) ? 1.6 : 0.34, caption: "And backwards, as far as you like.")
            }
            writeBeats()
            exit(0)
        }
        if env["KAIMARA_SHOT_ONLY"] == "debug" {
            // Trace and Live debugging, on programs written here.
            let py = ws.root.appendingPathComponent("linked.py").standardizedFileURL
            try? "class Node:\n    def __init__(self, value):\n        self.value = value\n        self.next = None\n\ndef push(head, value):\n    node = Node(value)\n    node.next = head\n    return node\n\nhead = None\nfor n in [3, 1, 4]:\n    head = push(head, n)\n\nalias = head\nalias.value = 99\nprint(head.value)\n".write(to: py, atomically: true, encoding: .utf8)
            ws.open(py)
            _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
            ws.debug.mode = .trace
            ws.rightPanel = .debug
            await shot("trace-empty")
            ws.debug.mode = .live
            await shot("live-empty")
            ws.debug.mode = .trace
            ws.trace.input = "5 7"
            ws.trace.start()
            _ = await waitUntil(30) { ws.trace.phase == .loaded }
            await shot("trace-start")
            ws.trace.input = ""
            ws.trace.go(to: ws.trace.count - 3)
            await shot("trace-python")
            let cpp = ws.root.appendingPathComponent("grow.cpp").standardizedFileURL
            try? "#include <iostream>\n#include <vector>\n\nvoid addTo(std::vector<int>& v, int x) {\n    v.push_back(x);\n}\n\nint main() {\n    std::vector<int> nums = {1, 2};\n    std::vector<int> copy = nums;\n    addTo(nums, 3);\n    int* last = &nums[2];\n    *last = 30;\n    std::cout << nums.size() << \" \" << copy.size() << \"\\n\";\n    return 0;\n}\n".write(to: cpp, atomically: true, encoding: .utf8)
            ws.open(cpp)
            _ = await waitUntil(3) { ws.activeDocument?.url.standardizedFileURL == cpp && ws.activeDocument?.controller?.textView.window != nil }
            ws.trace.start()
            _ = await waitUntil(60) { ws.trace.phase == .loaded && ws.trace.file == cpp }
            ws.trace.jump(toLine: 13)
            await shot("trace-cpp")
            PanelLayout.shared.debugWidth = 420
            await shot("trace-narrow")
            PanelLayout.shared.debugWidth = 620
            ws.debug.toggleBreakpoint(cpp, line: 12)
            ws.debug.setCondition("x == 99", url: cpp, line: 5)
            ws.debug.addWatch("nums.size()")
            ws.debug.startOrContinue()
            _ = await waitUntil(60) { ws.debug.session.isStopped && !ws.debug.session.scopes.isEmpty }
            await wait(0.4)
            await shot("debug-live")
            ws.debug.stop()
            ws.debug.removeWatch("nums.size()")
            ws.debug.removeAllBreakpoints()
            await wait(0.5)
            exit(0)
        }
        for f in (env["KAIMARA_SHOT_FILES"] ?? "").split(separator: ",") { ws.open(ws.root.appendingPathComponent(String(f))) }
        if let first = ws.tabs.first { ws.activeTab = first.id }
        ws.rightPanel = .git
        await shot("editor-git")
        if let md = ws.tabs.first(where: { if case .document(let u) = $0.content { return u.pathExtension == "md" }; return false }) {
            ws.activeTab = md.id
            ws.rightPanel = nil
            await shot("markdown")
        }
        if let pdf = ws.tabs.first(where: { if case .document(let u) = $0.content { return u.pathExtension == "pdf" }; return false }) {
            ws.activeTab = pdf.id
            await shot("pdf")
        }
        // Inline edit: the prompt bar, then the diff under review (offline demo provider).
        if let code = ws.tabs.first(where: { if case .document(let u) = $0.content { return ["swift", "py", "ts", "js", "go", "rs"].contains(u.pathExtension) }; return false }) {
            ws.activeTab = code.id
            ws.rightPanel = nil
            ws.agent.selectedID = "demo"
            await wait(0.6)
            if let c = ws.activeDocument?.controller {
                let line = Int(env["KAIMARA_SHOT_LINE"] ?? "") ?? 4
                if let r = c.lineIndex.range(ofLine: line), let r2 = c.lineIndex.range(ofLine: line + 1) {
                    c.textView.setSelectedRange(NSRange(location: r.location, length: NSMaxRange(r2) - r.location))
                    c.textView.scrollRangeToVisible(r)
                }
                ws.startInlineEdit()
                await wait(0.3)
                c.inline?.model.instruction = "Explain what this does"
                await shot("inline-prompt")
                c.inline?.model.onSubmit()
                _ = await waitUntil(10) { c.inline?.model.phase == .reviewing }
                await shot("inline-diff")
                c.inline?.reject()
            }
        }
        // Autocomplete: a one-line suggestion, then a two-line one on a fresh line.
        if let line = Int(env["KAIMARA_SHOT_AUTOCOMPLETE"] ?? ""),
           let code = ws.tabs.first(where: { if case .document(let u) = $0.content { return u.pathExtension == "swift" }; return false }) {
            ws.activeTab = code.id
            ws.rightPanel = nil
            ws.agent.selectedID = "demo"
            Autocomplete.allowDemo = true
            Autocomplete.delay = 0.1
            await wait(0.6)
            if let c = ws.activeDocument?.controller, let r = c.lineIndex.range(ofLine: line) {
                NSApp.activate(ignoringOtherApps: true)
                c.focus()
                await wait(0.3)
                var end = NSMaxRange(r)
                if end > r.location, (c.text as NSString).character(at: end - 1) == 0x0A { end -= 1 }
                c.textView.setSelectedRange(NSRange(location: end, length: 0))
                c.textView.insertText(" ", replacementRange: c.textView.selectedRange())
                _ = await waitUntil(5) { c.autocomplete.isShowing }
                await shot("autocomplete-line")
                c.autocomplete.dismiss()
                c.textView.insertNewline(nil)
                _ = await waitUntil(5) { c.autocomplete.isShowing }
                await shot("autocomplete-block")
                c.autocomplete.dismiss()
                c.undo.undo(); c.undo.undo()
                ws.activeDocument?.isDirty = false
            }
            Autocomplete.allowDemo = false
        }
        // The agent panel: a plan with a code block, then the @ file picker.
        if env["KAIMARA_SHOT_PLAN"] != nil {
            ws.rightPanel = .agent
            ws.agent.selectedID = "demo"
            ws.agent.mode = .plan
            ws.agent.send("Add a short note to the README")
            _ = await waitUntil(20) { !ws.agent.isRunning && ws.agent.items.count > 1 }
            await shot("agent-plan")
            ws.agent.draft = "Explain @"
            ws.agent.loadFileList()
            ws.agent.focusRequest += 1
            await shot("agent-mention")
            ws.agent.draft = ""
            ws.agent.mode = .agent
            ws.agent.newConversation()
        }
        // A real Claude Code turn (uses the signed-in plan; Haiku): the
        // permission card, then the finished steps. Settings are restored after.
        if let prompt = env["KAIMARA_SHOT_CLAUDE"] {
            let agent = ws.agent
            let (oldID, oldModel) = (agent.selectedID, agent.providers.first { $0.id == "claude-code" }?.model)
            ws.rightPanel = .agent
            agent.selectedID = "claude-code"
            agent.setModel(env["KAIMARA_SHOT_CLAUDE_MODEL"] ?? "haiku")
            agent.mode = .agent
            agent.newConversation()
            await wait(0.5)
            agent.send(prompt)
            if await waitUntil(90, { agent.pendingPermission != nil }) {
                await wait(0.4)
                await shot("claude-permission")
                agent.pendingPermission?.1(.allow(remember: []))
            }
            _ = await waitUntil(90) {
                if agent.pendingPermission != nil { agent.pendingPermission?.1(.allow(remember: [])) }
                return !agent.isRunning
            }
            await wait(0.6)
            await shot("claude-done")
            agent.newConversation()
            if let oldModel { agent.setModel(oldModel) }
            agent.selectedID = oldID
        }
        // Find in the open file.
        if let q = env["KAIMARA_SHOT_FIND"], let f = env["KAIMARA_SHOT_FIND_FILE"] {
            ws.rightPanel = nil
            ws.open(ws.root.appendingPathComponent(f))
            _ = await waitUntil(3) { ws.activeDocument?.controller?.textView.window != nil }
            ws.showFind(replace: env["KAIMARA_SHOT_REPLACE"] != nil)
            await wait(0.3)
            ws.find.query = q
            if let r = env["KAIMARA_SHOT_REPLACE"] { ws.find.replacement = r }
            await wait(0.5)
            await shot("find")
            ws.find.close()
        }
        // Search in the project.
        if let q = env["KAIMARA_SHOT_SEARCH"] {
            ws.rightPanel = nil
            ws.showSearch()
            if let r = env["KAIMARA_SHOT_REPLACE"] { ws.search.showReplace = true; ws.search.replacement = r }
            ws.search.query = q
            _ = await waitUntil(5) { !ws.search.searching }
            await wait(0.4)
            await shot("search")
            ws.search.query = ""
            ws.search.showReplace = false
        }
        // LaTeX: source and the built preview side by side.
        if let tex = ws.tabs.first(where: { if case .document(let u) = $0.content { return u.pathExtension == "tex" }; return false }) {
            ws.activeTab = tex.id
            ws.rightPanel = nil
            ws.markdownMode = .split
            if let d = ws.activeDocument { _ = await waitUntil(60) { d.latex.state == .built || d.latex.state == .failed } }
            await shot("latex")
        }
        // The agent's changes in the editor and in the review tab.
        if env["KAIMARA_SHOT_AGENT_FILE"] != nil, let code = ws.tabs.first(where: { if case .document(let u) = $0.content { return u.pathExtension == "swift" }; return false }),
           case .document(let url) = code.content {
            ws.activeTab = code.id
            ws.rightPanel = .agent
            ws.agent.selectedID = "demo"
            ws.agent.send("Tidy \(ws.relativePath(url))")
            _ = await waitUntil(20) { !ws.agent.isRunning && !ws.agent.pendingFiles.isEmpty }
            await shot("agent-changes")
            ws.rightPanel = nil
            ws.show(.agentChanges)
            await shot("agent-review")
            ws.activeTab = code.id
            ws.rightPanel = nil
            await shot("agent-changes-wide")
            ws.agent.newConversation()
        }
        if let code = ws.tabs.first { ws.activeTab = code.id }
        ws.rightPanel = .agent
        ws.agent.selectedID = "demo"
        ws.agent.send("Add a short note to the README")
        _ = await waitUntil(20) { !ws.agent.isRunning && ws.agent.items.count > 1 }
        await shot("agent")
        // The terminal: the user's shell, and an approved agent command in the Agent tab.
        if env["KAIMARA_SHOT_TERMINAL"] != nil {
            ws.agent.newConversation()
            ws.toggleTerminal()
            await wait(1.5)
            (ws.terminal.active?.view as? LocalProcessTerminalView)?.send(txt: "ls\r")
            await wait(0.8)
            await shot("terminal-shell")
            let cmd = env["KAIMARA_SHOT_TERMINAL"]!
            ws.agent.alwaysAllowed.insert(cmd)
            ws.agent.send("run " + cmd)
            _ = await waitUntil(20) { !ws.agent.isRunning }
            await shot("terminal-agent")
            ws.terminal.shutdown()
        }
        ws.rightPanel = nil
        ws.show(.history)
        await shot("history")
        AppModel.shared.palette(.all)
        await shot("palette")
        exit(0)
    }

    /// Leaves the benchmark file unmodified on disk (nothing is saved).
    private static func ws_cleanup(_ tv: KaimaraTextView) {
        tv.undoManager?.removeAllActions()
        AppModel.shared.workspace?.documents.values.forEach { $0.isDirty = false }
    }
}
