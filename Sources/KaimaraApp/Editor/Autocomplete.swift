import Agent
import AppKit
import Providers

/// Inline autocomplete: after a short pause in typing at the end of a line,
/// asks the model for what comes next and shows it as dim "ghost" text at the
/// caret. Tab accepts it (one undoable insert), Esc dismisses it, typing the
/// characters it shows keeps it, anything else drops it.
///
/// The ghost is drawn in the caret overlay; extra lines sit in a gap opened
/// under the caret's line with paragraph spacing (layout only: the text,
/// undo history and dirty state are untouched until Tab).
@MainActor
final class Autocomplete {
    struct Source {
        /// Identifies the provider configuration, to reuse the provider.
        var key: String
        var model: String
        var makeProvider: () throws -> ChatProvider
        var path: String
        var language: String
    }

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "editor.autocomplete") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "editor.autocomplete") }
    }
    /// Pause after the last keystroke before asking.
    static var delay: TimeInterval = 0.45
    /// The end-to-end check turns demo suggestions on without touching the user's defaults.
    static var allowDemo = false
    static var demoSuggestions: Bool { allowDemo || UserDefaults.standard.bool(forKey: "autocomplete.demo") }

    unowned let controller: EditorController
    /// Where suggestions come from right now; nil turns them off for this editor.
    var source: () -> Source? = { nil }

    private(set) var suggestion: String?
    /// Caret offset the suggestion is inserted at.
    private(set) var anchor = 0
    private var lengthAtShow = 0
    private var pending: DispatchWorkItem?
    private var task: Task<Void, Never>?
    private var provider: (key: String, provider: ChatProvider)?
    private var gapRange: NSRange?
    private let view = SuggestionView(frame: .zero)
    /// After Esc, stay quiet until the text changes.
    private var dismissedAtLength: Int?
    /// Counts edits, so a reply for older text is thrown away.
    private var version = 0

    init(controller: EditorController) { self.controller = controller }

    var isShowing: Bool { suggestion != nil }

    // MARK: Events from the editor

    /// After every text change.
    func textChanged() {
        version += 1
        dismissedAtLength = nil
        if let s = suggestion, consumeTyped(s) { return }
        clear()
        schedule()
    }

    /// After the selection settles; a caret that left the anchor drops the suggestion.
    func selectionChanged() {
        let sel = controller.textView.selectedRange()
        if suggestion != nil, sel.length > 0 || sel.location != anchor { clear() }
        if sel.length > 0 || (pending != nil && sel.location != expectedCaret) { cancelPending() }
    }

    /// Tab: inserts the suggestion. False when there is none.
    @discardableResult
    func accept() -> Bool {
        guard let s = suggestion else { return false }
        let at = anchor
        clear()
        // Its own undo step, not merged with the typing before it.
        let tv = controller.textView
        tv.breakUndoCoalescing()
        tv.insertText(s, replacementRange: NSRange(location: at, length: 0))
        tv.breakUndoCoalescing()
        controller.undo.setActionName("Autocomplete")
        controller.flash(range: NSRange(location: at, length: (s as NSString).length))
        return true
    }

    /// Esc: hides the suggestion. False when there is none.
    @discardableResult
    func dismiss() -> Bool {
        guard suggestion != nil || pending != nil || task != nil else { return false }
        let had = suggestion != nil
        clear()
        cancelPending()
        dismissedAtLength = (controller.textView.string as NSString).length
        return had
    }

    /// Re-lays out the ghost (width or theme changed).
    func render() {
        guard let s = suggestion else { return }
        show(s)
    }

    // MARK: Asking

    private var expectedCaret = -1

    private func schedule() {
        cancelPending()
        guard Self.isEnabled, controller.inline == nil, dismissedAtLength == nil else { return }
        let tv = controller.textView
        let sel = tv.selectedRange()
        guard sel.length == 0, tv.window?.firstResponder === tv, tv.isEditable else { return }
        guard Completion.shouldSuggest(text: tv.string as NSString, caret: sel.location) else { return }
        expectedCaret = sel.location
        let item = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.request()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: item)
    }

    private func cancelPending() {
        pending?.cancel(); pending = nil
        task?.cancel(); task = nil
    }

    private func request() {
        guard let src = source() else { return }
        let tv = controller.textView
        let caret = tv.selectedRange().location
        guard caret == expectedCaret, tv.selectedRange().length == 0, controller.inline == nil else { return }
        let ns = tv.string as NSString
        let ctx = Completion.context(text: ns, caret: caret, path: src.path, language: src.language)
        let chat: ChatProvider
        do {
            if let p = provider, p.key == src.key { chat = p.provider } else {
                chat = try src.makeProvider()
                provider = (src.key, chat)
            }
        } catch { return }   // no key yet: suggestions simply don't appear
        let req = Completion.request(model: src.model, context: ctx)
        let startVersion = version
        task = Task { [weak self] in
            var reply = ""
            do {
                for try await event in chat.stream(req) {
                    if Task.isCancelled { return }
                    if case .textDelta(let t) = event {
                        reply += t
                        // Enough for a suggestion: stop paying for more.
                        if reply.components(separatedBy: "\n").count > Completion.maxLines + 2 { break }
                    }
                }
            } catch { return }
            guard let self, !Task.isCancelled, self.version == startVersion else { return }
            self.task = nil
            let text = Completion.clean(reply, context: ctx)
            let now = self.controller.textView.selectedRange()
            guard !text.isEmpty, now.length == 0, now.location == caret, self.controller.inline == nil else { return }
            self.anchor = caret
            self.lengthAtShow = (self.controller.textView.string as NSString).length
            self.show(text)
        }
    }

    /// Typing what the ghost shows keeps the rest of it.
    private func consumeTyped(_ s: String) -> Bool {
        let tv = controller.textView
        let ns = tv.string as NSString
        let caret = tv.selectedRange().location
        let n = ns.length - lengthAtShow
        guard n > 0, caret == anchor + n, tv.selectedRange().length == 0, n <= (s as NSString).length,
              ns.substring(with: NSRange(location: anchor, length: n)) == (s as NSString).substring(to: n) else { return false }
        let rest = (s as NSString).substring(from: n)
        anchor = caret
        lengthAtShow = ns.length
        if rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { clear(); return true }
        show(rest, animated: false)
        return true
    }

    // MARK: Drawing

    private func show(_ text: String, animated: Bool = true) {
        let tv = controller.textView
        suggestion = text
        let lines = text.components(separatedBy: "\n")
        let lineHeight = controller.paragraphStyle.minimumLineHeight
        // Extra lines need room under the caret's line.
        clearGap()
        if lines.count > 1, let storage = tv.textStorage {
            let ns = tv.string as NSString
            let para = ns.paragraphRange(for: NSRange(location: min(anchor, ns.length), length: 0))
            if para.length > 0 {
                let style = controller.paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
                style.paragraphSpacing = CGFloat(lines.count - 1) * lineHeight
                storage.addAttribute(.paragraphStyle, value: style, range: para)
                gapRange = para
                redrawRuler()
            }
        }
        guard let caretRect = caretRect(at: anchor) else { return }
        let lineRect = controller.caretLineRect(at: anchor)
        let textX = tv.textContainerOrigin.x + (tv.textContainer?.lineFragmentPadding ?? 5)
        let p = controller.currentPalette
        view.block = .init(frame: NSRect(x: 0, y: lineRect.minY, width: tv.bounds.width, height: lineHeight * CGFloat(lines.count)),
                           lines: lines, firstX: caretRect.minX, textX: textX, lineHeight: lineHeight,
                           font: controller.font, color: p.secondaryText.withAlphaComponent(0.75))
        if view.superview == nil { tv.overlay.addSubview(view) }
        if animated && !tv.overlay.reduceMotion {
            view.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                view.animator().alphaValue = 1
            }
        } else {
            view.alphaValue = 1
        }
    }

    private func clear() {
        guard suggestion != nil else { return }
        suggestion = nil
        view.removeFromSuperview()
        view.block = nil
        clearGap()
    }

    private func clearGap() {
        guard let r = gapRange, let storage = controller.textView.textStorage else { return }
        gapRange = nil
        if NSMaxRange(r) <= storage.length {
            storage.addAttribute(.paragraphStyle, value: controller.paragraphStyle, range: r)
        }
        redrawRuler()
        if controller.agentChanges.hasChanges { controller.agentChanges.render() }
    }

    /// The gap moves the lines under it; the line numbers follow after layout.
    private func redrawRuler() {
        let ruler = controller.ruler
        DispatchQueue.main.async { ruler.needsDisplay = true; ruler.displayIfNeeded() }
    }

    private func caretRect(at location: Int) -> NSRect? {
        let tv = controller.textView
        guard let tlm = tv.textLayoutManager, let tcm = tlm.textContentManager,
              let loc = tcm.location(tcm.documentRange.location, offsetBy: location) else { return nil }
        tlm.ensureLayout(for: NSTextRange(location: loc))
        var rect: NSRect?
        tlm.enumerateTextSegments(in: NSTextRange(location: loc), type: .selection, options: [.rangeNotRequired]) { _, r, _, _ in
            rect = r; return false
        }
        let o = tv.textContainerOrigin
        return rect?.offsetBy(dx: o.x, dy: o.y)
    }
}

/// The suggested text: the first line continues at the caret, the others
/// start at the text margin, all in a dim colour.
final class SuggestionView: NSView {
    struct Block {
        var frame: NSRect
        var lines: [String]
        var firstX: CGFloat
        var textX: CGFloat
        var lineHeight: CGFloat
        var font: NSFont
        var color: NSColor
    }
    var block: Block? {
        didSet { frame = block?.frame ?? .zero; needsDisplay = true }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let b = block else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: b.font, .foregroundColor: b.color]
        let natural = ceil(b.font.ascender - b.font.descender + b.font.leading)
        for (i, line) in b.lines.enumerated() {
            let y = CGFloat(i) * b.lineHeight + (b.lineHeight - natural) / 2
            NSAttributedString(string: line.replacingOccurrences(of: "\t", with: "    "), attributes: attrs)
                .draw(at: NSPoint(x: i == 0 ? b.firstX : b.textX, y: y))
        }
    }
}
