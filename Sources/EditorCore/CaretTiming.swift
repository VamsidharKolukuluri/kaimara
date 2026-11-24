import CoreGraphics
import Foundation

/// How the caret is drawn.
public enum CaretStyle: String, CaseIterable, Sendable, Codable {
    /// Eased opacity blink and a short glide between positions.
    case smooth
    /// Hard on/off blink, no glide (the AppKit default behaviour).
    case classic
    /// Always visible, never blinks.
    case solid
}

/// Pure timing model for the editor caret: blink phase, idle resume and glide
/// interpolation. Drawing code samples it each frame; tests drive it with
/// synthetic timestamps. All times are in seconds.
public struct CaretTiming: Sendable, Equatable {
    public var style: CaretStyle
    /// When true (Reduce Motion), the caret blinks without fades or glides.
    public var reduceMotion: Bool
    /// Full blink period (visible -> hidden -> visible).
    public var period: Double = 1.15
    /// After the last keystroke or caret move the caret stays solid this long.
    public var idleDelay: Double = 0.5
    /// Duration of the glide to a new position.
    public var glideDuration: Double = 0.08

    public private(set) var lastActivity: Double = 0
    private(set) var glideFrom: CGPoint = .zero
    private(set) var glideTo: CGPoint = .zero
    private(set) var glideStart: Double = -1
    private var placed = false

    public init(style: CaretStyle = .smooth, reduceMotion: Bool = false) {
        self.style = style
        self.reduceMotion = reduceMotion
    }

    var glides: Bool { style == .smooth && !reduceMotion }
    var fades: Bool { style == .smooth && !reduceMotion }

    /// Records typing or a caret move at `time`, which keeps the caret solid.
    /// `immediate` jumps without a glide (used for large jumps, e.g. go-to-line,
    /// where gliding across the screen would feel like lag).
    public mutating func moved(to point: CGPoint, at time: Double, immediate: Bool = false) {
        lastActivity = time
        if !glides || immediate || !placed {
            placed = true
            glideFrom = point; glideTo = point; glideStart = time - glideDuration
            return
        }
        // Start from wherever the caret is drawn right now, so rapid moves
        // chain smoothly instead of snapping back.
        glideFrom = position(at: time)
        glideTo = point
        glideStart = time
    }

    /// Caret opacity in 0...1 at `time`.
    public func opacity(at time: Double) -> Double {
        if style == .solid { return 1 }
        let idle = time - lastActivity
        if idle < idleDelay { return 1 }
        // Phase 0 starts fully visible when blinking resumes.
        let phase = ((idle - idleDelay) / period).truncatingRemainder(dividingBy: 1)
        if !fades {
            return phase < 0.5 ? 1 : 0
        }
        // Raised cosine: 1 -> 0 -> 1 with ease-in-out at both ends.
        return 0.5 + 0.5 * cos(phase * 2 * .pi)
    }

    /// Where to draw the caret at `time` (eases out toward the target).
    public func position(at time: Double) -> CGPoint {
        guard glides, placed else { return glideTo }
        let t = (time - glideStart) / glideDuration
        if t >= 1 { return glideTo }
        if t <= 0 { return glideFrom }
        let e = Self.easeOut(t)
        return CGPoint(x: glideFrom.x + (glideTo.x - glideFrom.x) * e,
                       y: glideFrom.y + (glideTo.y - glideFrom.y) * e)
    }

    /// True while the caret is still gliding or fading, i.e. a redraw is needed.
    public func isAnimating(at time: Double) -> Bool {
        if style == .solid { return false }
        if glides && time - glideStart < glideDuration { return true }
        return time - lastActivity >= idleDelay
    }

    public var target: CGPoint { glideTo }

    /// Cubic ease-out.
    public static func easeOut(_ t: Double) -> Double {
        let c = min(max(t, 0), 1)
        return 1 - pow(1 - c, 3)
    }
}

/// Policy for the subtle fade-in of newly typed characters.
public struct TypingFadePolicy: Sendable, Equatable {
    public var enabled: Bool
    public var reduceMotion: Bool
    public var duration: Double = 0.1
    public var maxLines = 5_000
    public var maxBytes = 1_000_000

    public init(enabled: Bool = true, reduceMotion: Bool = false) {
        self.enabled = enabled; self.reduceMotion = reduceMotion
    }

    /// Whether inserted text should fade in for a document of this size.
    public func shouldFade(lineCount: Int, utf16Length: Int, insertedLength: Int) -> Bool {
        enabled && !reduceMotion && lineCount <= maxLines && utf16Length * 2 <= maxBytes
            && insertedLength > 0 && insertedLength <= 8 // typing, not pastes
    }

    /// Opacity of a character inserted at `insertedAt`, sampled at `time`.
    public func alpha(insertedAt: Double, time: Double) -> Double {
        let t = (time - insertedAt) / duration
        // Starts at 0.35 rather than 0 so a glyph is never invisible in the frame it is typed.
        return 0.35 + 0.65 * CaretTiming.easeOut(t)
    }
}
