import AppKit
import EditorCore
import QuartzCore

/// NSTextView (TextKit 2) with Cairn's own caret. The system insertion point
/// is suppressed and replaced by `CaretOverlay`.
final class CairnTextView: NSTextView {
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
        isTyping = true
        super.keyDown(with: event)
        isTyping = false
        LatencyProbe.shared.keyHandled(eventTimestamp: event.timestamp, handlerStart: start, handlerEnd: CACurrentMediaTime())
    }

    override func insertNewline(_ sender: Any?) {
        // Auto-indent: keep the current line's leading whitespace.
        let loc = selectedRange().location
        let indent = leadingIndentation(ofLineAt: loc, in: string)
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
    }

    override func insertTab(_ sender: Any?) {
        // Tab accepts an autocomplete suggestion when one is showing.
        if controller?.autocomplete.accept() == true { return }
        insertText("    ", replacementRange: selectedRange())
    }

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
/// `CAIRN_LATENCY=1`; results print to stderr every 100 keystrokes.
@MainActor
final class LatencyProbe {
    static let shared = LatencyProbe()
    let enabled = ProcessInfo.processInfo.environment["CAIRN_LATENCY"] == "1"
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
