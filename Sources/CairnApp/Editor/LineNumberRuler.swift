import AppKit

/// Quiet line numbers for a TextKit 2 text view. Draws only the layout
/// fragments intersecting the visible rect; line numbers come from the
/// controller's incrementally maintained `LineIndex` (a binary search each).
final class LineNumberRuler: NSRulerView {
    weak var controller: EditorController?
    private weak var textView: NSTextView?

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 44
    }

    required init(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let controller, let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return }
        let palette = ThemeStore.shared.palette
        palette.background.setFill()
        bounds.fill()

        let digits = max(3, String(controller.lineIndex.lineCount).count)
        let font = NSFont.monospacedDigitSystemFont(ofSize: EditorController.fontSize - 2, weight: .regular)
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: font]).width
        let width = ceil(CGFloat(digits) * digitWidth + 26)
        if abs(ruleThickness - width) > 0.5 {
            DispatchQueue.main.async { self.ruleThickness = width }
        }

        let visible = textView.visibleRect
        let origin = textView.textContainerOrigin
        let sel = textView.selectedRange().location
        let currentLine = controller.lineIndex.lineNumber(at: sel)
        let dim: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette.secondaryText.withAlphaComponent(0.55)]
        let bright: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette.secondaryText]

        let start = tlm.textLayoutFragment(for: CGPoint(x: 0, y: max(0, visible.minY - origin.y)))?.rangeInElement.location ?? tcm.documentRange.location
        tlm.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: origin.y)
            if frame.minY > visible.maxY { return false }
            let offset = tcm.offset(from: tcm.documentRange.location, to: fragment.rangeInElement.location)
            let line = controller.lineIndex.lineNumber(at: offset)
            let firstLine = fragment.textLineFragments.first?.typographicBounds ?? CGRect(x: 0, y: 0, width: 0, height: frame.height)
            let label = NSAttributedString(string: "\(line)", attributes: line == currentLine ? bright : dim)
            let size = label.size()
            let yInText = frame.minY + firstLine.minY + (firstLine.height - size.height) / 2
            let p = self.convert(NSPoint(x: 0, y: yInText), from: textView)
            label.draw(at: NSPoint(x: self.ruleThickness - size.width - 10, y: p.y))
            // Debugging marks, in the margin left of the number: a dot for a
            // breakpoint, a pointer for the line the program is paused on.
            let midY = p.y + size.height / 2
            if controller.breakpoints.contains(line) {
                palette.lane(4).setFill()
                NSBezierPath(ovalIn: NSRect(x: 5, y: midY - 4, width: 8, height: 8)).fill()
                if controller.conditionalBreakpoints.contains(line), controller.debugLine != line {
                    // A condition: two short strokes in the page colour, an equals sign in the dot.
                    palette.background.setFill()
                    NSRect(x: 7, y: midY - 1.75, width: 4, height: 1).fill()
                    NSRect(x: 7, y: midY + 0.75, width: 4, height: 1).fill()
                }
            }
            if let runs = controller.lineRuns[line], runs > 1, controller.debugLine != line, !controller.breakpoints.contains(line) {
                // Trace: this line has run several times so far (a loop, a function called again).
                let count = NSAttributedString(string: runs > 99 ? "99+" : "×\(runs)", attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium),
                    .foregroundColor: palette.accent.withAlphaComponent(0.75)])
                count.draw(at: NSPoint(x: 3, y: midY - count.size().height / 2))
            }
            if controller.debugLine == line {
                let arrow = NSBezierPath()
                let onDot = controller.breakpoints.contains(line)
                arrow.move(to: NSPoint(x: onDot ? 7.5 : 6, y: midY - (onDot ? 2.6 : 4.5)))
                arrow.line(to: NSPoint(x: onDot ? 11.5 : 13.5, y: midY))
                arrow.line(to: NSPoint(x: onDot ? 7.5 : 6, y: midY + (onDot ? 2.6 : 4.5)))
                arrow.close()
                // On a breakpoint's dot the pointer is drawn in the page colour, so both read.
                (controller.breakpoints.contains(line) ? palette.background : palette.accent).setFill()
                arrow.fill()
            }
            return true
        }
    }

    /// The line beside a point in the ruler.
    private func line(at point: NSPoint) -> Int? {
        guard let textView, let controller, let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager else { return nil }
        let y = textView.convert(point, from: self).y - textView.textContainerOrigin.y
        guard let fragment = tlm.textLayoutFragment(for: CGPoint(x: 0, y: max(0, y))),
              fragment.layoutFragmentFrame.maxY >= y else { return nil }
        return controller.lineIndex.lineNumber(at: tcm.offset(from: tcm.documentRange.location, to: fragment.rangeInElement.location))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let line = line(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return controller?.onBreakpointMenu?(line)
    }

    /// A click beside a line sets or clears its breakpoint.
    override func mouseDown(with event: NSEvent) {
        guard let controller, controller.onToggleBreakpoint != nil,
              let line = line(at: convert(event.locationInWindow, from: nil)) else { return super.mouseDown(with: event) }
        controller.onToggleBreakpoint?(line)
    }
}
