import AppKit
import EditorCore
import QuartzCore

/// Draws the caret, the current-line wash and edit flashes as Core Animation
/// layers above the text. Blinking and gliding are CA animations evaluated by
/// the render server, so the app's main thread does no per-frame work: an idle
/// editor schedules no timers and redraws nothing.
final class CaretOverlay: NSView {
    let caret = CALayer()
    let line = CALayer()

    var style: CaretStyle = .smooth
    var reduceMotion = false
    /// Mirrors `CaretTiming` defaults so the drawing matches the tested model.
    let timing = CaretTiming()

    private(set) var isBlinking = false
    private var hasPosition = false
    /// Caret visible at all (false in non-key windows, with a selection, or while hidden).
    var active = false { didSet { if active != oldValue { updateVisibility() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        line.actions = ["position": NSNull(), "bounds": NSNull()]
        caret.cornerRadius = 1
        caret.actions = ["position": NSNull(), "bounds": NSNull(), "opacity": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(line)
        layer?.addSublayer(caret)
        caret.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func setColors(caret c: NSColor, line l: NSColor) {
        caret.backgroundColor = c.cgColor
        line.backgroundColor = l.cgColor
    }

    /// Moves the caret to `rect` (text view coordinates).
    /// `typing` marks moves caused by inserting text; those use a slightly
    /// shorter glide so the caret feels attached to the text.
    func moveCaret(to rect: NSRect, lineRect: NSRect, typing: Bool) {
        let target = CGPoint(x: rect.midX, y: rect.midY)
        let glides = style == .smooth && !reduceMotion && hasPosition && !caret.isHidden
        let from = caret.presentation()?.position ?? caret.position
        let distance = hypot(target.x - from.x, target.y - from.y)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caret.bounds = CGRect(origin: .zero, size: rect.size)
        caret.position = target
        // Long jumps (go to line, clicks far away) snap: a long glide reads as lag.
        if glides && distance > 0.5 && distance < 600 {
            let a = CABasicAnimation(keyPath: "position")
            a.fromValue = NSValue(point: from)
            a.toValue = NSValue(point: target)
            a.duration = typing ? 0.06 : timing.glideDuration
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.215, 0.61, 0.355, 1) // cubic ease-out
            caret.add(a, forKey: "glide")
        } else {
            caret.removeAnimation(forKey: "glide")
        }
        moveLine(to: lineRect)
        CATransaction.commit()
        hasPosition = true
        restartBlink()
    }

    private func moveLine(to r: NSRect) {
        let target = CGPoint(x: r.midX, y: r.midY)
        let old = line.presentation()?.position ?? line.position
        line.bounds = CGRect(origin: .zero, size: r.size)
        line.position = target
        if style == .smooth && !reduceMotion && !line.isHidden && abs(old.y - target.y) > 0.5 && abs(old.y - target.y) < 400 {
            let a = CABasicAnimation(keyPath: "position")
            a.fromValue = NSValue(point: old)
            a.toValue = NSValue(point: target)
            a.duration = 0.12
            a.timingFunction = CAMediaTimingFunction(name: .easeOut)
            line.add(a, forKey: "glide")
        }
    }

    /// Solid now; blinking resumes after the idle delay. The blink is one
    /// repeating CA animation with a delayed begin time, not a timer.
    func restartBlink() {
        caret.removeAnimation(forKey: "blink")
        caret.opacity = 1
        isBlinking = false
        guard active, style != .solid else { return }
        let anim: CAAnimation
        if style == .smooth && !reduceMotion {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 0
            a.duration = timing.period / 2
            a.autoreverses = true
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            anim = a
        } else {
            let a = CAKeyframeAnimation(keyPath: "opacity")
            a.values = [1, 0]
            a.keyTimes = [0, 0.5, 1]
            a.calculationMode = .discrete
            a.duration = timing.period
            anim = a
        }
        anim.beginTime = CACurrentMediaTime() + timing.idleDelay
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        // A fading 2 pt caret does not need 120 Hz; cap the compositing rate.
        anim.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 30, preferred: 30)
        caret.add(anim, forKey: "blink")
        isBlinking = true
    }

    private func updateVisibility() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        caret.isHidden = !active
        line.isHidden = false
        CATransaction.commit()
        if active { restartBlink() } else { caret.removeAllAnimations(); isBlinking = false }
    }

    func setLineVisible(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.isHidden = !visible
        CATransaction.commit()
    }

    private var bandLayers: [String: [CALayer]] = [:]

    /// Persistent washes, in named groups ("inline", "agent") so features
    /// do not clear each other's. New bands fade in briefly.
    func setBands(_ bands: [(NSRect, NSColor)], group: String = "inline") {
        guard let host = layer else { return }
        var layers = bandLayers[group] ?? []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while layers.count > bands.count { layers.removeLast().removeFromSuperlayer() }
        while layers.count < bands.count {
            let l = CALayer()
            l.actions = ["position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
            host.insertSublayer(l, at: 0)
            if !reduceMotion {
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 0
                a.toValue = 1
                a.duration = 0.18
                l.add(a, forKey: "in")
            }
            layers.append(l)
        }
        for (l, b) in zip(layers, bands) {
            l.frame = b.0
            l.backgroundColor = b.1.cgColor
        }
        bandLayers[group] = layers
        CATransaction.commit()
    }

    private var noteLayers: [CATextLayer] = []

    /// Short dimmed texts beside lines (a paused program's values). New ones fade in.
    func setNotes(_ notes: [(NSPoint, NSAttributedString)]) {
        guard let host = layer else { return }
        if notes.isEmpty && noteLayers.isEmpty { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while noteLayers.count > notes.count { noteLayers.removeLast().removeFromSuperlayer() }
        while noteLayers.count < notes.count {
            let l = CATextLayer()
            l.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "string": NSNull()]
            l.contentsScale = window?.backingScaleFactor ?? 2
            l.truncationMode = .end
            host.addSublayer(l)
            if !reduceMotion {
                let a = CABasicAnimation(keyPath: "opacity")
                a.fromValue = 0
                a.toValue = 1
                a.duration = 0.22
                l.add(a, forKey: "in")
            }
            noteLayers.append(l)
        }
        for (l, n) in zip(noteLayers, notes) {
            let size = n.1.size()
            l.string = n.1
            l.frame = NSRect(x: n.0.x, y: n.0.y, width: ceil(size.width) + 2, height: ceil(size.height))
        }
        CATransaction.commit()
    }

    private var ghostViews: [GhostLinesView] = []

    /// Removed lines drawn in the gaps opened for them (they are not in the buffer).
    func setGhosts(_ ghosts: [GhostLinesView.Block]) {
        while ghostViews.count > ghosts.count { ghostViews.removeLast().removeFromSuperview() }
        while ghostViews.count < ghosts.count {
            let v = GhostLinesView(frame: .zero)
            addSubview(v)
            ghostViews.append(v)
        }
        for (v, g) in zip(ghostViews, ghosts) { v.block = g }
    }

    /// A warm wash over changed lines that fades out (agent or git edits).
    func flash(_ rects: [NSRect], color: NSColor) {
        guard !rects.isEmpty, let host = layer else { return }
        for r in rects.prefix(200) {
            let l = CALayer()
            l.frame = r
            l.backgroundColor = color.cgColor
            l.cornerRadius = 3
            l.opacity = 0
            host.insertSublayer(l, below: caret)
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 0
            a.duration = reduceMotion ? 0.6 : 1.5
            a.timingFunction = CAMediaTimingFunction(name: .easeIn)
            CATransaction.begin()
            CATransaction.setCompletionBlock { l.removeFromSuperlayer() }
            l.add(a, forKey: "flash")
            CATransaction.commit()
        }
    }
}

/// A block of removed lines, drawn like editor text but dimmed, on a soft wash.
final class GhostLinesView: NSView {
    struct Block {
        var frame: NSRect
        var lines: [String]
        var textX: CGFloat
        var lineHeight: CGFloat
        var font: NSFont
        var textColor: NSColor
        var wash: NSColor
        var marker: NSColor
    }
    var block: Block? {
        didSet {
            frame = block?.frame ?? .zero
            needsDisplay = true
        }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let b = block else { return }
        b.wash.setFill()
        bounds.fill()
        b.marker.setFill()
        NSRect(x: 0, y: 0, width: 2, height: bounds.height).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: b.font, .foregroundColor: b.textColor,
            .strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: b.textColor.withAlphaComponent(0.35),
        ]
        let natural = ceil(b.font.ascender - b.font.descender + b.font.leading)
        for (i, line) in b.lines.enumerated() {
            let y = CGFloat(i) * b.lineHeight + (b.lineHeight - natural) / 2
            guard y < dirtyRect.maxY, y + b.lineHeight > dirtyRect.minY else { continue }
            NSAttributedString(string: line.replacingOccurrences(of: "\t", with: "    "), attributes: attrs)
                .draw(at: NSPoint(x: b.textX, y: y))
        }
    }
}
