import AppKit
import EditorCore
import QuartzCore

/// NSTextView (TextKit 2) with Kaimara's own caret. The system insertion point
/// is suppressed and replaced by `CaretOverlay`.
final class KaimaraTextView: NSTextView {
    let overlay = CaretOverlay(frame: .zero)
    weak var controller: EditorController?
    /// Set while a keystroke is being handled, so the caret uses the typing glide.
    private(set) var isTyping = false
    private var caretUpdateScheduled = false
    private var caretTyping = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if overlay.superview == nil {
            overlay.frame = bounds
            overlay.autoresizingMask = [.width, .height]
            addSubview(overlay)
        }
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowStateChanged), name: name, object: window)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(windowStateChanged), name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowStateChanged), name: NSApplication.didBecomeActiveNotification, object: nil)
        windowStateChanged()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - frame.width) > 0.5
        super.setFrameSize(newSize)
        overlay.frame = bounds
        if widthChanged, let c = controller, c.inline != nil || c.agentChanges.hasChanges || c.autocomplete.isShowing {
            DispatchQueue.main.async {
                c.inline?.relayout()
                c.agentChanges.render()
                c.autocomplete.render()
            }
        }
    }

    /// Esc in the editor cancels or rejects an inline edit, or dismisses a suggestion.
    override func cancelOperation(_ sender: Any?) {
        if let inline = controller?.inline { inline.reject() }
        else if controller?.autocomplete.dismiss() == true {}
        else { super.cancelOperation(sender) }
    }

    /// The caret only shows (and blinks) when it would natively: key window,
    /// active app, visible window, first responder, empty selection.
    @objc func windowStateChanged() {
        let visible = window?.occlusionState.contains(.visible) ?? false
        let focused = window?.isKeyWindow == true && window?.firstResponder === self && NSApp.isActive
        overlay.active = visible && focused && selectedRange().length == 0
        hideSystemIndicator()
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        DispatchQueue.main.async { self.windowStateChanged(); self.controller?.updateCaret(typing: false) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { controller?.autocomplete.dismiss() }
        DispatchQueue.main.async { self.windowStateChanged() }
        return ok
    }

    // MARK: Suppress the system insertion point

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {}

    override func updateInsertionPointStateAndRestartTimer(_ restartFlag: Bool) {
        // AppKit's insertion point is hidden and replaced by CaretOverlay, so
        // skip its per-keystroke update and blink timer entirely.
        hideSystemIndicator()
    }

    /// On macOS 14+ TextKit 2 text views draw the caret with an
    /// NSTextInsertionIndicator subview; hide it so it neither shows nor animates.
    private func hideSystemIndicator() {
        for case let indicator as NSTextInsertionIndicator in subviews where indicator.displayMode != .hidden {
            indicator.displayMode = .hidden
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if let indicator = subview as? NSTextInsertionIndicator { indicator.displayMode = .hidden }
        if subview !== overlay, overlay.superview === self {
            // Keep the caret above text fragment views.
            addSubview(overlay, positioned: .above, relativeTo: nil)
        }
    }

    // MARK: Typing

    override func keyDown(with event: NSEvent) {
        let start = CACurrentMediaTime()
        // ⌥↑ / ⌥↓ move the line, ⇧⌥↓ duplicates it (as in VS Code).
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 126 || event.keyCode == 125, controller?.inline == nil {
            if mods == .option { moveLines(up: event.keyCode == 126); return }
            if mods == [.option, .shift], event.keyCode == 125 { duplicateLines(); return }
        }
        isTyping = true
        super.keyDown(with: event)
        isTyping = false
        LatencyProbe.shared.keyHandled(eventTimestamp: event.timestamp, handlerStart: start, handlerEnd: CACurrentMediaTime())
    }

    /// The text as NSString, without a copy.
    private var ns: NSString { textStorage?.mutableString ?? (string as NSString) }
    private var language: SourceLanguage { controller?.language ?? .plainText }
    /// The file's own indent step (tabs, or 2 or 4 spaces), worked out when first needed.
    private lazy var indentUnit: String = Editing.indentUnit(of: string)

    /// Applies an editing command as one undo step.
    private func apply(_ change: TextChange?, name: String) {
        guard let change, isEditable else { NSSound.beep(); return }
        super.insertText(change.text, replacementRange: change.range)
        setSelectedRange(change.selection)
        undoManager?.setActionName(name)
    }

    override func insertNewline(_ sender: Any?) {
        // Keep the line's indentation; go one step deeper after an opener, and put a waiting closer on its own line.
        let sel = selectedRange()
        guard sel.length == 0 else {
            let indent = leadingIndentation(ofLineAt: sel.location, in: string)
            super.insertNewline(sender)
            if !indent.isEmpty { super.insertText(indent, replacementRange: selectedRange()) }
            return
        }
        let r = Editing.newline(ns, at: sel.location, unit: indentUnit, language: language)
        super.insertText(r.text, replacementRange: sel)
        if r.caretOffset != (r.text as NSString).length { setSelectedRange(NSRange(location: sel.location + r.caretOffset, length: 0)) }
    }

    override func insertTab(_ sender: Any?) {
        // Tab accepts an autocomplete suggestion when one is showing.
        if controller?.autocomplete.accept() == true { return }
        let sel = selectedRange()
        // A selection across lines is indented as a block.
        if sel.length > 0, ns.substring(with: sel).contains("\n") {
            apply(Editing.indent(ns, selection: sel, unit: indentUnit), name: "Indent")
        } else {
            super.insertText(indentUnit, replacementRange: sel)
        }
    }

    override func insertBacktab(_ sender: Any?) {
        if let change = Editing.outdent(ns, selection: selectedRange(), unit: indentUnit) { apply(change, name: "Outdent") }
    }

    /// Typing a bracket or a quote closes it, types over a closer that is
    /// already there, or wraps the selection.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        if replacementRange.location == NSNotFound, !hasMarkedText(), let s = string as? String, s.count == 1, let c = s.first,
           controller?.inline == nil, let action = Editing.pair(typing: c, in: ns, selection: selectedRange(), language: language) {
            let sel = selectedRange()
            switch action {
            case .insert(let text, let caretOffset):
                super.insertText(text, replacementRange: replacementRange)
                setSelectedRange(NSRange(location: sel.location + caretOffset, length: 0))
            case .skip:
                setSelectedRange(NSRange(location: sel.location + 1, length: 0))
            case .wrap(let open, let close):
                let inner = ns.substring(with: sel)
                super.insertText(open + inner + close, replacementRange: sel)
                setSelectedRange(NSRange(location: sel.location + (open as NSString).length, length: sel.length))
            }
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    /// Backspace inside an empty pair takes the closer with it.
    override func deleteBackward(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0, language != .plainText, let pair = Editing.emptyPair(in: ns, at: sel.location) {
            super.insertText("", replacementRange: pair)
            return
        }
        super.deleteBackward(sender)
    }

    // MARK: Line commands (Edit menu)

    func toggleComment() {
        guard let token = Editing.commentToken(for: language) else { NSSound.beep(); return }
        apply(Editing.toggleComment(ns, selection: selectedRange(), token: token), name: "Toggle Comment")
    }

    func moveLines(up: Bool) { apply(Editing.moveLines(ns, selection: selectedRange(), up: up), name: up ? "Move Line Up" : "Move Line Down") }
    func duplicateLines() { apply(Editing.duplicateLines(ns, selection: selectedRange()), name: "Duplicate Line") }
    func indentLines() { apply(Editing.indent(ns, selection: selectedRange(), unit: indentUnit), name: "Indent") }
    func outdentLines() { apply(Editing.outdent(ns, selection: selectedRange(), unit: indentUnit), name: "Outdent") }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        // AppKit sets the selection several times per keystroke; position the
        // caret once, later in this same run-loop pass (before the frame commits).
        caretTyping = caretTyping || isTyping
        if !caretUpdateScheduled {
            caretUpdateScheduled = true
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { [weak self] in
                guard let self else { return }
                self.caretUpdateScheduled = false
                let typing = self.caretTyping
                self.caretTyping = false
                self.controller?.selectionChanged(typing: typing)
            }
        }
        let empty = selectedRange().length == 0
        if overlay.active != (empty && window?.isKeyWindow == true && window?.firstResponder === self) {
            windowStateChanged()
        }
    }
}

/// Measures keystroke latency: from the hardware event timestamp (and from
/// the start of `keyDown`) to the end of the run-loop pass in which Core
/// Animation commits the frame containing the new glyph. Enabled with
/// `KAIMARA_LATENCY=1`; results print to stderr every 100 keystrokes.
@MainActor
final class LatencyProbe {
    static let shared = LatencyProbe()
    let enabled = ProcessInfo.processInfo.environment["KAIMARA_LATENCY"] == "1"
    private var pending: (event: TimeInterval, handler: CFTimeInterval)?
    private(set) var eventToCommit: [Double] = []
    private(set) var handlerToCommit: [Double] = []
    /// Time spent inside keyDown: text insertion, layout invalidation, incremental reparse and re-colouring.
    private(set) var handlerWork: [Double] = []
    private var observer: CFRunLoopObserver?
    var onReport: (([Double], [Double]) -> Void)?

    private init() {
        guard enabled else { return }
        // Order after Core Animation's commit observer (2_000_000).
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.commit() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func keyHandled(eventTimestamp: TimeInterval, handlerStart: CFTimeInterval, handlerEnd: CFTimeInterval) {
        guard enabled else { return }
        handlerWork.append((handlerEnd - handlerStart) * 1000)
        pending = (eventTimestamp, handlerStart)
    }

    private func commit() {
        guard let p = pending else { return }
        pending = nil
        eventToCommit.append((ProcessInfo.processInfo.systemUptime - p.event) * 1000)
        handlerToCommit.append((CACurrentMediaTime() - p.handler) * 1000)
        if eventToCommit.count % 100 == 0 { report() }
    }

    func report() {
        func stats(_ v: [Double]) -> String {
            let s = v.sorted()
            guard !s.isEmpty else { return "n=0" }
            let p = { (q: Double) in s[min(s.count - 1, Int(Double(s.count) * q))] }
            return String(format: "n=%d median=%.2fms p95=%.2fms max=%.2fms", s.count, p(0.5), p(0.95), s.last!)
        }
        FileHandle.standardError.write(Data("latency event->commit: \(stats(eventToCommit))\nlatency keyDown->commit: \(stats(handlerToCommit))\nlatency keyDown work: \(stats(handlerWork))\n".utf8))
        onReport?(eventToCommit, handlerToCommit)
    }
}
