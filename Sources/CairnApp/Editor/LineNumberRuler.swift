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
            return true
        }
    }
}
