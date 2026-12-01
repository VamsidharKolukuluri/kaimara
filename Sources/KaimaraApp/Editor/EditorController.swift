import Agent
import AppKit
import EditorCore
import MarkdownRender
import Themes

/// Owns one document's text view, its line index and its incremental
/// tree-sitter highlighter. Highlighting covers only the visible range plus a
/// margin and runs synchronously after each edit (well under a millisecond for
/// typical edits), so a typed character is coloured in the same frame it appears.
@MainActor
final class EditorController: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
    let scrollView: NSScrollView
    let textView: KaimaraTextView
    let ruler: LineNumberRuler

    // Debugging: breakpoints (line numbers) shown in the ruler, and the line the program is paused on.
    var breakpoints: Set<Int> = [] { didSet { if breakpoints != oldValue { ruler.needsDisplay = true } } }
    var debugLine: Int? { didSet { if debugLine != oldValue { refreshDebugLine(); ruler.needsDisplay = true } } }
    /// The marked line is where the program crashed: washed in the error colour.
    var debugLineIsError = false { didSet { if debugLineIsError != oldValue { refreshDebugLine() } } }
    /// Trace: how many times each line has run up to the step shown (drawn in the ruler when more than once).
    var lineRuns: [Int: Int] = [:] { didSet { if lineRuns != oldValue { ruler.needsDisplay = true } } }
    /// A click in the ruler beside a line.
    var onToggleBreakpoint: ((Int) -> Void)?
    /// Lines were added or removed above breakpoints: their new line numbers.
    /// The menu for a right-click beside a line.
    var onBreakpointMenu: ((Int) -> NSMenu?)?
    /// The second value maps each surviving breakpoint's old line to its new one.
    var onBreakpointsMoved: ((Set<Int>, [Int: Int]) -> Void)?
    /// Breakpoints that stop only when a condition holds: drawn differently in the ruler.
    var conditionalBreakpoints: Set<Int> = [] { didSet { if conditionalBreakpoints != oldValue { ruler.needsDisplay = true } } }
    /// While paused: values to show after lines ("total = 6"), by line number.
    var inlineValues: [Int: String] = [:] { didSet { if inlineValues != oldValue { refreshInlineValues() } } }
    private var inlineValuesShown = false
    private var debugBandShown = false
    let language: SourceLanguage
    private(set) var lineIndex: LineIndex
    private let highlighter: IncrementalHighlighter?
    private var palette: Palette
    private var highlighted = NSRange(location: 0, length: 0)
    private var highlightScheduled = false
    private var glow = false

    var onTextChange: (() -> Void)?
    /// After every edit (find and search highlights follow the text).
    var onEdit: (() -> Void)?
    /// The inline edit (⌘I) in progress, if any.
    var inline: InlineEditor?
    var currentPalette: Palette { palette }
    /// The agent's pending changes drawn in this editor.
    lazy var agentChanges = AgentChanges(controller: self)
    /// Ghost-text suggestions at the caret.
    lazy var autocomplete = Autocomplete(controller: self)
    var onCaretMove: ((Int, Int) -> Void)?

    /// Large documents skip extras (syntax highlighting above 5 MB).
    let isLarge: Bool

    static var fontSize: CGFloat = 13
    var font: NSFont { NSFont.monospacedSystemFont(ofSize: Self.fontSize, weight: .regular) }

    /// Markdown source is coloured from the swift-markdown parse instead of tree-sitter.
    let isMarkdown: Bool

    init(text: String, language: SourceLanguage, markdown: Bool = false, palette: Palette, glow: Bool) {
        self.language = language
        self.isMarkdown = markdown
        self.palette = palette
        self.glow = glow
        let ns = text as NSString
        isLarge = ns.length > 1_000_000
        lineIndex = LineIndex(ns: ns)
        highlighter = (ns.length <= 5_000_000 && language != .plainText && language != .latex) ? IncrementalHighlighter(language: language) : nil

        scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = true
        scrollView.borderType = .noBorder
        // The editor sits below the tab bar, not under the titlebar: without
        // this the scroll view adds a titlebar-height inset and the line-number
        // ruler grows up over the tabs.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.clipsToBounds = true

        textView = KaimaraTextView(usingTextLayoutManager: true)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 12, height: 16)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        // Find is Kaimara's own bar (FindBar), which highlights every match.
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.insertionPointColor = .clear
        textView.wantsLayer = true

        scrollView.documentView = textView
        ruler = LineNumberRuler(textView: textView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        super.init()
        textView.controller = self
        ruler.controller = self
        // Set the text before attaching delegates so opening a file parses once.
        textView.string = text
        textView.delegate = self
        textView.textStorage?.delegate = self
        applyBaseAttributes()
        highlighter?.reset(text: text)
        apply(palette: palette, glow: glow)

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
    }

    var text: String { textView.string }

    /// Each document keeps its own undo history (the window's is shared by all tabs).
    let undo = UndoManager()
    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    // MARK: Appearance

    var paragraphStyle: NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        let natural = ceil(font.ascender - font.descender + font.leading)
        let lineHeight = ceil(natural * 1.5)
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        p.tabStops = []
        p.defaultTabInterval = font.advancement(forGlyph: font.glyph(withName: "space")).width * 4
        return p
    }

    private var baselineOffset: CGFloat {
        let natural = ceil(font.ascender - font.descender + font.leading)
        return (ceil(natural * 1.5) - natural) / 2
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: palette.text, .paragraphStyle: paragraphStyle, .baselineOffset: baselineOffset]
    }

    private func applyBaseAttributes() {
        guard let storage = textView.textStorage else { return }
        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: NSRange(location: 0, length: storage.length))
        storage.endEditing()
        textView.typingAttributes = baseAttributes
    }

    func apply(palette: Palette, glow: Bool) {
        self.palette = palette
        self.glow = glow
        textView.backgroundColor = palette.background
        scrollView.backgroundColor = palette.background
        textView.selectedTextAttributes = [.backgroundColor: palette.selection]
        textView.textStorage?.addAttribute(.foregroundColor, value: palette.text, range: NSRange(location: 0, length: textView.textStorage?.length ?? 0))
        textView.typingAttributes = baseAttributes
        textView.overlay.setColors(caret: palette.caret, line: palette.lineHighlight)
        ruler.needsDisplay = true
        highlighted = NSRange(location: 0, length: 0)
        highlightVisible(force: true)
        inline?.decorate()
        agentChanges.render()
        autocomplete.render()
        if !findHighlights.isEmpty || findCurrent != nil {
            let (h, c) = (findHighlights, findCurrent)
            findHighlights = []; findCurrent = nil
            setFindHighlights(h, current: c)
        }
    }

    func applyIfChanged(palette: Palette, glow: Bool) {
        if palette.theme != self.palette.theme || glow != self.glow { apply(palette: palette, glow: glow) }
    }

    func setCaretStyle(_ style: CaretStyle, reduceMotion: Bool) {
        guard style != textView.overlay.style || reduceMotion != textView.overlay.reduceMotion else { return }
        textView.overlay.style = style
        textView.overlay.reduceMotion = reduceMotion
        textView.overlay.restartBlink()
    }

    // MARK: Edits

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            let old = NSRange(location: editedRange.location, length: editedRange.length - delta)
            let ns = textStorage.string as NSString
            let before = lineIndex
            lineIndex.apply(replacing: old, insertedLength: editedRange.length, in: ns)
            moveBreakpoints(replaced: old, before: before)
            highlighter?.edit(replacing: old, with: editedRange.length, newText: textStorage.string,
                              oldLines: before, newLines: lineIndex, deferParse: deferParsing)
        }
    }

    /// Above 5,000 lines the reparse moves off the keystroke path: the glyph
    /// is drawn first in the colours already there, and the tree catches up
    /// right after the frame (consecutive keystrokes share one reparse).
    var deferParsing: Bool { lineIndex.lineCount > 5_000 }
    private var catchUpScheduled = false

    func textDidChange(_ notification: Notification) {
        // Typing re-colours only the visible lines (the margin is filled in
        // lazily on scroll), keeping the per-keystroke work small.
        highlighted = NSRange(location: 0, length: 0)
        if highlighter?.needsParse == true {
            if !catchUpScheduled {
                catchUpScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard let self else { return }
                    self.catchUpScheduled = false
                    self.highlighter?.reparseIfNeeded()
                    self.highlighted = NSRange(location: 0, length: 0)
                    self.highlightVisible(force: true, margin: 0)
                }
            }
        } else {
            highlightVisible(force: true, margin: 0)
        }
        ruler.needsDisplay = true
        refreshDebugLine()
        onTextChange?()
        onEdit?()
        agentChanges.textChanged()
        autocomplete.textChanged()
    }

    /// Replaces the whole text (file changed on disk) and flashes changed lines.
    func reload(text newText: String) {
        let old = textView.string
        guard old != newText else { return }
        let sel = textView.selectedRange()
        autocomplete.dismiss()
        let changed = changedLineRange(old: old, new: newText)
        textView.string = newText
        undo.removeAllActions()
        applyBaseAttributes()
        lineIndex = LineIndex(ns: newText as NSString)
        highlighter?.reset(text: newText)
        highlighted = NSRange(location: 0, length: 0)
        highlightVisible(force: true)
        let len = (newText as NSString).length
        textView.setSelectedRange(NSRange(location: min(sel.location, len), length: 0))
        ruler.needsDisplay = true
        agentChanges.render()
        if let changed { flash(lines: changed) }
    }

    /// The smallest block of lines that differs between two texts (common prefix/suffix).
    private func changedLineRange(old: String, new: String) -> ClosedRange<Int>? {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        var p = 0
        while p < a.count, p < b.count, a[p] == b[p] { p += 1 }
        var s = 0
        while s < a.count - p, s < b.count - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
        let last = b.count - 1 - s
        return last >= p ? (p + 1)...(last + 1) : nil
    }

    /// Full-width rects of the line fragments covering `range` (text view coordinates).
    func lineRects(_ range: NSRange) -> [NSRect] {
        var rects: [NSRect] = []
        enumerateSegments(range) { r in
            let full = NSRect(x: 0, y: r.minY, width: self.textView.bounds.width, height: r.height)
            if let last = rects.last, abs(last.minY - full.minY) < 0.5 { return }
            rects.append(full)
        }
        return rects
    }

    /// The line rect at a character offset (also for an empty last line).
    func caretLineRect(at location: Int) -> NSRect {
        var rect: NSRect?
        if let tlm = textView.textLayoutManager, let r = textRange(NSRange(location: location, length: 0)) {
            tlm.enumerateTextSegments(in: r, type: .selection, options: [.rangeNotRequired]) { _, seg, _, _ in rect = seg; return false }
        }
        let o = textView.textContainerOrigin
        let natural = ceil(font.ascender - font.descender + font.leading)
        let r = rect?.offsetBy(dx: o.x, dy: o.y) ?? NSRect(x: 0, y: o.y, width: 0, height: ceil(natural * 1.5))
        return NSRect(x: 0, y: r.minY, width: textView.bounds.width, height: max(r.height, ceil(natural * 1.5)))
    }

    // MARK: Find highlights

    /// Matches highlighted in the text (find bar or project search), and the current one.
    private(set) var findHighlights: [NSRange] = []
    private(set) var findCurrent: NSRange?

    /// Paints `ranges` behind the text (rendering attributes: no undo, no
    /// change to the document), the current match stronger.
    func setFindHighlights(_ ranges: [NSRange], current: NSRange?) {
        guard let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return }
        if ranges.isEmpty && current == nil && findHighlights.isEmpty && findCurrent == nil { return }
        tlm.removeRenderingAttribute(.backgroundColor, for: tcm.documentRange)
        findHighlights = ranges
        findCurrent = current
        let length = (textView.string as NSString).length
        let match = palette.accent.withAlphaComponent(0.22)
        let strong = palette.accent.withAlphaComponent(0.5)
        // Walk forward from the previous location instead of from the start each time.
        var loc = tcm.documentRange.location
        var at = 0
        for r in ranges.sorted(by: { $0.location < $1.location }) where NSMaxRange(r) <= length && r.location >= at {
            guard let s = tcm.location(loc, offsetBy: r.location - at), let e = tcm.location(s, offsetBy: r.length),
                  let tr = NSTextRange(location: s, end: e) else { break }
            tlm.addRenderingAttribute(.backgroundColor, value: r == current ? strong : match, for: tr)
            loc = s; at = r.location
        }
        if let current, !ranges.contains(current), NSMaxRange(current) <= length, let tr = textRange(current) {
            tlm.addRenderingAttribute(.backgroundColor, value: strong, for: tr)
        }
        ruler.needsDisplay = true
    }

    /// Applies replacements as one undo step (left unsaved, like typing).
    @discardableResult
    func applyEdits(_ edits: [ProjectSearch.Edit], actionName: String = "Replace") -> Int {
        guard !edits.isEmpty else { return 0 }
        let tv = textView
        tv.undoManager?.beginUndoGrouping()
        for e in edits.sorted(by: { $0.range.location > $1.range.location }) where tv.shouldChangeText(in: e.range, replacementString: e.text) {
            tv.textStorage?.replaceCharacters(in: e.range, with: e.text)
            tv.didChangeText()
        }
        tv.undoManager?.endUndoGrouping()
        tv.undoManager?.setActionName(actionName)
        return edits.count
    }

    func flash(range: NSRange) {
        guard range.length > 0 else { return }
        textView.overlay.flash(lineRects(range), color: palette.flash)
    }

    /// ⌘I: starts an inline edit on the selected lines (or the caret's line).
    func beginInlineEdit(_ setup: InlineEditor.Setup) {
        if let inline { inline.focus(); return }
        autocomplete.dismiss()
        let editor = InlineEditor(controller: self, setup: setup)
        inline = editor
        editor.begin()
    }

    func flash(lines: ClosedRange<Int>) {
        guard let start = lineIndex.range(ofLine: lines.lowerBound), let end = lineIndex.range(ofLine: min(lines.upperBound, lineIndex.lineCount)) else { return }
        let range = NSRange(location: start.location, length: NSMaxRange(end) - start.location)
        var rects: [NSRect] = []
        enumerateSegments(range) { rects.append(NSRect(x: 0, y: $0.minY, width: self.textView.bounds.width, height: $0.height)) }
        textView.overlay.flash(rects, color: palette.flash)
    }

    // MARK: Highlighting

    @objc private func scrolled() {
        guard !highlightScheduled else { return }
        highlightScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.highlightScheduled = false
            self.highlightVisible(force: false)
            self.inline?.positionBar()
            self.agentChanges.positionButtons()
        }
    }

    private func visibleCharacterRange() -> NSRange? {
        guard let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return nil }
        let rect = textView.visibleRect
        let top = tlm.textLayoutFragment(for: CGPoint(x: 0, y: rect.minY))?.rangeInElement.location ?? tcm.documentRange.location
        let bottom = tlm.textLayoutFragment(for: CGPoint(x: 0, y: rect.maxY))?.rangeInElement.endLocation ?? tcm.documentRange.endLocation
        let a = tcm.offset(from: tcm.documentRange.location, to: top)
        let b = tcm.offset(from: tcm.documentRange.location, to: bottom)
        return NSRange(location: a, length: max(0, b - a))
    }

    /// Colours the visible lines plus about two screens of margin. Skips work
    /// when the viewport is still inside the last highlighted range.
    func highlightVisible(force: Bool, margin: Int = 150) {
        guard (highlighter?.isEnabled ?? false) || (isMarkdown && !isLarge) || language == .latex, let visible = visibleCharacterRange(),
              let tlm = textView.textLayoutManager else { return }
        if !force, highlighted.length > 0, NSIntersectionRange(highlighted, visible) == visible { return }
        let firstLine = max(1, lineIndex.lineNumber(at: visible.location) - margin)
        let lastLine = min(lineIndex.lineCount, lineIndex.lineNumber(at: NSMaxRange(visible)) + margin)
        guard let a = lineIndex.range(ofLine: firstLine), let b = lineIndex.range(ofLine: lastLine) else { return }
        let range = NSRange(location: a.location, length: NSMaxRange(b) - a.location)
        guard let fullRange = textRange(range), let tcm = tlm.textContentManager else { return }
        // Token locations are computed from the range start, not the document
        // start, so the cost does not grow with the line number.
        let base = fullRange.location
        func local(_ r: NSRange) -> NSTextRange? {
            guard let s = tcm.location(base, offsetBy: r.location - range.location),
                  let e = tcm.location(s, offsetBy: r.length) else { return nil }
            return NSTextRange(location: s, end: e)
        }
        let tokens = isMarkdown
            ? MarkdownSourceTokens.tokens(in: textView.string).filter { NSIntersectionRange($0.range, range).length > 0 }
            : language == .latex ? LaTeXTokens.tokens(in: textView.string as NSString, range: range)
            : highlighter?.tokens(in: range) ?? []
        tlm.removeRenderingAttribute(.foregroundColor, for: fullRange)
        tlm.removeRenderingAttribute(.shadow, for: fullRange)
        for t in tokens {
            let clipped = NSIntersectionRange(t.range, range)
            guard clipped.length > 0, let r = local(clipped) else { continue }
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: palette.syntaxColor(t.kind.rawValue)]
            if glow, t.kind == .keyword || t.kind == .string {
                let s = NSShadow()
                s.shadowBlurRadius = 4
                s.shadowColor = palette.syntaxColor(t.kind.rawValue).withAlphaComponent(0.55)
                s.shadowOffset = .zero
                attrs[.shadow] = s
            }
            tlm.setRenderingAttributes(attrs, for: r)
        }
        // Remember only what was coloured with a margin, so a scroll fills it in.
        highlighted = margin > 0 ? range : NSRange(location: 0, length: 0)
        inline?.decorateText()
    }

    func textRange(_ r: NSRange) -> NSTextRange? {
        guard let tcm = textView.textLayoutManager?.textContentManager,
              let start = tcm.location(tcm.documentRange.location, offsetBy: r.location),
              let end = tcm.location(start, offsetBy: r.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    // MARK: Caret

    private var lastCaretLine = 0

    func selectionChanged(typing: Bool) {
        updateCaret(typing: typing)
        autocomplete.selectionChanged()
        let loc = textView.selectedRange().location
        let line = lineIndex.lineNumber(at: loc)
        if line != lastCaretLine { lastCaretLine = line; ruler.needsDisplay = true }
        onCaretMove?(line, lineIndex.column(at: loc))
        updateBracketMatch()
    }

    private var bracketsShown = false

    /// A soft wash on the bracket beside the caret and on its partner.
    private func updateBracketMatch() {
        let sel = textView.selectedRange()
        guard sel.length == 0, language != .plainText, inline == nil,
              let (a, b) = Editing.matchingBrackets(in: textView.textStorage?.mutableString ?? (textView.string as NSString), at: sel.location) else {
            if bracketsShown { bracketsShown = false; textView.overlay.setBands([], group: "brackets") }
            return
        }
        var bands: [(NSRect, NSColor)] = []
        for at in [a, b] {
            enumerateSegments(NSRange(location: at, length: 1)) { r in
                bands.append((r.insetBy(dx: -1, dy: 3), self.palette.accent.withAlphaComponent(0.20)))
            }
        }
        bracketsShown = true
        textView.overlay.setBands(bands, group: "brackets")
    }

    private func enumerateSegments(_ range: NSRange, _ body: (NSRect) -> Void) {
        guard let tlm = textView.textLayoutManager, let r = textRange(range) else { return }
        let origin = textView.textContainerOrigin
        tlm.enumerateTextSegments(in: r, type: .standard, options: [.rangeNotRequired]) { _, rect, _, _ in
            body(rect.offsetBy(dx: origin.x, dy: origin.y))
            return true
        }
    }

    /// Positions the caret and current-line layers from the text layout.
    func updateCaret(typing: Bool) {
        let sel = textView.selectedRange()
        let overlay = textView.overlay
        guard let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager,
              let loc = tcm.location(tcm.documentRange.location, offsetBy: sel.location) else { return }
        tlm.ensureLayout(for: NSTextRange(location: loc))
        var caretRect: NSRect?
        tlm.enumerateTextSegments(in: NSTextRange(location: loc), type: .selection, options: [.rangeNotRequired]) { _, rect, _, _ in
            caretRect = rect
            return false
        }
        let origin = textView.textContainerOrigin
        let natural = ceil(font.ascender - font.descender + font.leading)
        let lineHeight = ceil(natural * 1.5)
        var rect = caretRect?.offsetBy(dx: origin.x, dy: origin.y)
            ?? NSRect(x: origin.x, y: origin.y, width: 0, height: lineHeight)
        if rect.height < 1 { rect.size.height = lineHeight }
        // The segment spans the full (1.5x) line; the caret covers the glyphs only.
        let h = min(rect.height, natural + 2)
        let caret = NSRect(x: rect.minX - 1, y: rect.midY - h / 2, width: 2, height: h).integral
        let line = NSRect(x: 0, y: rect.minY, width: textView.bounds.width, height: rect.height)
        overlay.setLineVisible(sel.length == 0 && inline == nil)
        overlay.moveCaret(to: NSRect(x: caret.minX, y: caret.minY, width: 2, height: caret.height), lineRect: line, typing: typing)
    }

    // MARK: Debugging

    /// Breakpoints stay with their code when lines are added or removed above them.
    private func moveBreakpoints(replaced old: NSRange, before: LineIndex) {
        let delta = lineIndex.lineCount - before.lineCount
        guard delta != 0, !breakpoints.isEmpty else { return }
        let first = before.lineNumber(at: old.location)
        let last = before.lineNumber(at: NSMaxRange(old))
        var map: [Int: Int] = [:]
        for line in breakpoints {
            if line <= first { map[line] = line }
            else if line > last { map[line] = line + delta }   // between them: its line was deleted
        }
        let moved = Set(map.values)
        if moved != breakpoints {
            breakpoints = moved
            conditionalBreakpoints = Set(conditionalBreakpoints.compactMap { map[$0] })
            onBreakpointsMoved?(moved, map)
        }
    }

    /// The wash on the line the program is paused at.
    func refreshDebugLine() {
        refreshInlineValues()
        guard let debugLine, let r = lineIndex.range(ofLine: debugLine) else {
            // Called on every keystroke: nothing to do unless a wash is showing.
            if debugBandShown { debugBandShown = false; textView.overlay.setBands([], group: "debug") }
            return
        }
        debugBandShown = true
        var rect: NSRect?
        enumerateSegments(NSRange(location: r.location, length: max(1, r.length))) { rect = rect?.union($0) ?? $0 }
        guard let rect else { textView.overlay.setBands([], group: "debug"); return }
        textView.overlay.setBands([(NSRect(x: 0, y: rect.minY, width: 20_000, height: rect.height), (debugLineIsError ? palette.lane(4).withAlphaComponent(0.2) : palette.accent.withAlphaComponent(0.17)))], group: "debug")
    }

    /// A paused program's values, dimmed, after the end of the lines that mention them.
    private func refreshInlineValues() {
        guard !inlineValues.isEmpty else {
            // Called on every keystroke: nothing to do unless notes are showing.
            if inlineValuesShown { inlineValuesShown = false; textView.overlay.setNotes([]) }
            return
        }
        inlineValuesShown = true
        let ns = textView.string as NSString
        let noteFont = NSFont.monospacedSystemFont(ofSize: Self.fontSize - 1.5, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: noteFont, .foregroundColor: palette.secondaryText.withAlphaComponent(0.62)]
        let gap = ("    " as NSString).size(withAttributes: [.font: font]).width
        let letter = ("0" as NSString).size(withAttributes: [.font: noteFont]).width
        let edge = textView.visibleRect.maxX - 10
        var notes: [(NSPoint, NSAttributedString)] = []
        for (line, text) in inlineValues.sorted(by: { $0.key < $1.key }) {
            guard var r = lineIndex.range(ofLine: line) else { continue }
            while r.length > 0, [10, 13].contains(ns.character(at: NSMaxRange(r) - 1)) { r.length -= 1 }
            guard r.length > 0 else { continue }
            // The last piece of the line (it may wrap): the note goes after its end.
            var last: NSRect?
            enumerateSegments(NSRange(location: NSMaxRange(r) - 1, length: 1)) { last = $0 }
            guard let last else { continue }
            // Cut with an ellipsis at the edge of the page; too little room shows nothing.
            let room = Int((edge - last.maxX - gap) / letter)
            guard room >= 8 else { continue }
            let note = NSAttributedString(string: text.count > room ? String(text.prefix(room - 1)) + "…" : text, attributes: attributes)
            notes.append((NSPoint(x: last.maxX + gap, y: last.minY + (last.height - ceil(note.size().height)) / 2), note))
        }
        textView.overlay.setNotes(notes)
    }

    /// Shows `line` without moving the caret's column needlessly (the debugger arriving at a line).
    func reveal(line: Int) {
        guard let r = lineIndex.range(ofLine: max(1, min(line, lineIndex.lineCount))) else { return }
        textView.setSelectedRange(NSRange(location: r.location, length: 0))
        textView.scrollRangeToVisible(r)
        refreshDebugLine()
    }

    /// Scrolls so `line` is in view, leaving the caret and the focus where they are (a trace step).
    func scrollToShow(line: Int) {
        guard let r = lineIndex.range(ofLine: max(1, min(line, lineIndex.lineCount))) else { return }
        var rect: NSRect?
        enumerateSegments(NSRange(location: r.location, length: max(1, r.length))) { rect = rect?.union($0) ?? $0 }
        guard let rect else { return }
        let visible = textView.visibleRect
        if rect.minY < visible.minY + 24 || rect.maxY > visible.maxY - 24 {
            textView.scroll(NSPoint(x: 0, y: max(0, rect.midY - visible.height / 3)))
        }
        refreshDebugLine()
    }

    // MARK: Navigation

    /// Moves to `line`; `select` (a range within the line) is selected and flashed.
    func goTo(line: Int, select: NSRange? = nil) {
        guard let r = lineIndex.range(ofLine: max(1, min(line, lineIndex.lineCount))) else { return }
        var sel = NSRange(location: r.location, length: 0)
        if let select, select.location + select.length <= r.length {
            sel = NSRange(location: r.location + select.location, length: select.length)
        }
        textView.setSelectedRange(sel)
        textView.scrollRangeToVisible(sel.length > 0 ? sel : r)
        textView.window?.makeFirstResponder(textView)
        if sel.length > 0 { flash(range: sel) }
    }

    func focus() { textView.window?.makeFirstResponder(textView) }

}
