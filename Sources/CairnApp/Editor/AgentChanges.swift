import Agent
import AppKit
import GitKit
import SwiftUI

/// Shows the agent's pending (not yet kept or reverted) hunks inside an open
/// editor: added lines on a green wash, removed lines as dimmed "ghost" lines
/// in a gap where they used to be, and small Keep / Revert buttons per hunk.
///
/// Line numbers come from the diff of the file on disk, so decorations show
/// only while the buffer matches the disk (no unsaved edits) and no inline
/// edit is open. Gaps are paragraph spacing, a layout attribute: the text,
/// the undo history and the dirty state are untouched.
@MainActor
final class AgentChanges {
    unowned let controller: EditorController
    /// True while the buffer matches the file on disk.
    var isClean: () -> Bool = { true }
    var onKeep: (AgentModel.PendingHunk) -> Void = { _ in }
    var onRevert: (AgentModel.PendingHunk) -> Void = { _ in }

    private(set) var items: [AgentModel.PendingHunk] = []
    private var marks: [ChangeMarks] = []
    private var gapRanges: [NSRange] = []
    private var buttons: [String: NSHostingView<HunkActions>] = [:]
    private var shown = false

    init(controller: EditorController) { self.controller = controller }

    var hasChanges: Bool { !items.isEmpty }

    func update(_ items: [AgentModel.PendingHunk]) {
        let changed = items.map(\.id) != self.items.map(\.id)
        self.items = items
        if changed { marks = items.map { ChangeMarks(hunk: $0.hunk) } }
        if changed || shown != (!items.isEmpty && isClean() && controller.inline == nil) { render() }
    }

    /// Called after every text change: unsaved edits hide the decorations
    /// (their line numbers no longer apply); undoing back to the saved text brings them back.
    func textChanged() {
        guard !items.isEmpty else { return }
        if shown != (isClean() && controller.inline == nil) { render() }
    }

    // MARK: Rendering

    func render() {
        clearGaps()
        let overlay = controller.textView.overlay
        guard !items.isEmpty, controller.inline == nil, isClean() else {
            overlay.setBands([], group: "agent")
            overlay.setGhosts([])
            removeButtons()
            shown = false
            return
        }
        shown = true
        let p = controller.currentPalette
        let lineHeight = controller.paragraphStyle.minimumLineHeight
        let lines = controller.lineIndex
        var bands: [(NSRect, NSColor)] = []

        // Gaps first: they move everything below them.
        var ghostPlacements: [(ChangeMarks.Ghost, NSRange, Bool)] = []  // ghost, paragraph, gap above (else below)
        for m in marks {
            for g in m.ghosts {
                guard let place = paragraph(forAnchor: g.anchorLine) else { continue }
                let style = controller.paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
                let gap = CGFloat(g.lines.count) * lineHeight + 4
                if place.above { style.paragraphSpacingBefore = gap } else { style.paragraphSpacing = gap }
                controller.textView.textStorage?.addAttribute(.paragraphStyle, value: style, range: place.range)
                gapRanges.append(place.range)
                ghostPlacements.append((g, place.range, place.above))
            }
        }

        for m in marks {
            for n in m.addedLines {
                guard let r = lines.range(ofLine: n) else { continue }
                for rect in controller.lineRects(r) {
                    bands.append((rect, p.diffAdded.withAlphaComponent(0.14)))
                    bands.append((NSRect(x: 0, y: rect.minY, width: 2, height: rect.height), p.diffAdded.withAlphaComponent(0.85)))
                }
            }
        }
        let textX = controller.textView.textContainerOrigin.x + (controller.textView.textContainer?.lineFragmentPadding ?? 5)
        let width = controller.textView.bounds.width
        var ghosts: [GhostLinesView.Block] = []
        for (g, para, above) in ghostPlacements {
            let rects = controller.lineRects(para)
            guard let first = rects.first, let last = rects.last else { continue }
            let h = CGFloat(g.lines.count) * lineHeight
            let y = above ? first.minY - h - 2 : last.maxY + 2
            ghosts.append(.init(frame: NSRect(x: 0, y: y, width: width, height: h), lines: g.lines, textX: textX,
                                lineHeight: lineHeight, font: controller.font,
                                textColor: p.secondaryText.withAlphaComponent(0.8),
                                wash: p.diffRemoved.withAlphaComponent(0.12), marker: p.diffRemoved.withAlphaComponent(0.85)))
        }
        overlay.setBands(bands, group: "agent")
        overlay.setGhosts(ghosts)
        positionButtons()
    }

    /// The paragraph to open a gap at for removed lines anchored at `line`:
    /// above that line, or below the previous one when the anchor is past the
    /// last line (removal at the end of the file).
    private func paragraph(forAnchor line: Int) -> (range: NSRange, above: Bool)? {
        let lines = controller.lineIndex
        let ns = controller.textView.string as NSString
        if line <= lines.lineCount, let r = lines.range(ofLine: line) {
            let para = ns.paragraphRange(for: NSRange(location: r.location, length: 0))
            if para.length > 0 { return (para, true) }
        }
        let prev = min(line - 1, lines.lineCount)
        guard prev >= 1, let r = lines.range(ofLine: prev) else { return nil }
        let para = ns.paragraphRange(for: NSRange(location: r.location, length: 0))
        return para.length > 0 ? (para, false) : nil
    }

    private func clearGaps() {
        guard let storage = controller.textView.textStorage else { return }
        for r in gapRanges where NSMaxRange(r) <= storage.length {
            storage.addAttribute(.paragraphStyle, value: controller.paragraphStyle, range: r)
        }
        gapRanges = []
    }

    // MARK: Hunk buttons

    /// Keep / Revert at the right edge of each hunk's first line; only for hunks in view.
    func positionButtons() {
        guard shown else { removeButtons(); return }
        let tv = controller.textView
        let visible = tv.visibleRect
        var live = Set<String>()
        for (item, m) in zip(items, marks) {
            let line = min(max(1, m.firstLine), controller.lineIndex.lineCount)
            guard let r = controller.lineIndex.range(ofLine: line), let rect = controller.lineRects(r).first else { continue }
            // Ghosts sit in the gap above their anchor: put the buttons at the top of the change.
            let ghostAbove = m.ghosts.first.map { $0.anchorLine == line } ?? false
            let top = ghostAbove ? rect.minY - CGFloat(m.ghosts[0].lines.count) * controller.paragraphStyle.minimumLineHeight - 2 : rect.minY
            let size = NSSize(width: 118, height: 22)
            let frame = NSRect(x: visible.maxX - size.width - 18, y: top + (min(rect.height, 30) - size.height) / 2,
                               width: size.width, height: size.height)
            guard frame.intersects(visible) else { continue }
            live.insert(item.id)
            let host = buttons[item.id] ?? {
                let h = NSHostingView(rootView: HunkActions(palette: controller.currentPalette,
                                                            keep: { [weak self] in self?.onKeep(item) },
                                                            revert: { [weak self] in self?.onRevert(item) }))
                controller.scrollView.addSubview(h)
                buttons[item.id] = h
                return h
            }()
            host.frame = controller.scrollView.convert(frame, from: tv).integral
        }
        for (id, h) in buttons where !live.contains(id) { h.removeFromSuperview(); buttons[id] = nil }
    }

    private func removeButtons() {
        for h in buttons.values { h.removeFromSuperview() }
        buttons = [:]
    }

    /// Scrolls to the next (or previous) change after the caret; wraps around.
    func reveal(next: Bool) {
        let lines = marks.map(\.firstLine).sorted()
        guard !lines.isEmpty else { return }
        let caret = controller.lineIndex.lineNumber(at: controller.textView.selectedRange().location)
        let target = next ? (lines.first { $0 > caret } ?? lines[0]) : (lines.last { $0 < caret } ?? lines[lines.count - 1])
        controller.goTo(line: min(target, controller.lineIndex.lineCount))
    }
}

/// The small per-hunk controls drawn at the right edge of a change.
struct HunkActions: View {
    let palette: Palette
    let keep: () -> Void
    let revert: () -> Void
    @State private var hover: String?

    var body: some View {
        HStack(spacing: 2) {
            button("Revert", revert)
            button("Keep", keep, primary: true)
        }
        .padding(2)
        .background(Capsule().fill(Color(nsColor: palette.panel)))
        .overlay(Capsule().stroke(palette.hairline))
        .font(.system(size: 11, weight: .medium))
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    private func button(_ title: String, _ action: @escaping () -> Void, primary: Bool = false) -> some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(Capsule().fill(primary ? palette.tint.opacity(hover == title ? 0.28 : 0.18)
                                           : palette.fg.opacity(hover == title ? 0.08 : 0)))
                .foregroundStyle(primary ? palette.fg : palette.dim)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 ? title : (hover == title ? nil : hover) }
    }
}
