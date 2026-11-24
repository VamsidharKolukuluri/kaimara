import Foundation
import Testing
@testable import EditorCore

@Suite struct CaretTimingTests {
    @Test func solidWhileTypingThenBlinks() {
        var c = CaretTiming(style: .smooth)
        c.moved(to: .zero, at: 10)
        #expect(c.opacity(at: 10.0) == 1)
        #expect(c.opacity(at: 10.49) == 1, "stays solid during the idle delay")
        // Blink resumes fully visible, reaches 0 at half a period, back to 1 at a full period.
        #expect(abs(c.opacity(at: 10.5) - 1) < 1e-9)
        #expect(abs(c.opacity(at: 10.5 + c.period / 2)) < 1e-9)
        #expect(abs(c.opacity(at: 10.5 + c.period) - 1) < 1e-9)
        let quarter = c.opacity(at: 10.5 + c.period / 4)
        #expect(abs(quarter - 0.5) < 1e-9, "eased: half opacity at a quarter period")
    }

    @Test func typingResetsBlink() {
        var c = CaretTiming(style: .smooth)
        c.moved(to: .zero, at: 0)
        #expect(c.opacity(at: 0.5 + c.period / 2) < 0.01)
        c.moved(to: CGPoint(x: 8, y: 0), at: 0.5 + c.period / 2)
        #expect(c.opacity(at: 0.5 + c.period / 2 + 0.01) == 1)
    }

    @Test func classicIsHardOnOff() {
        var c = CaretTiming(style: .classic)
        c.moved(to: .zero, at: 0)
        let samples = stride(from: 0.5, to: 3, by: 0.05).map { c.opacity(at: $0) }
        #expect(Set(samples) == [0, 1])
    }

    @Test func solidNeverBlinks() {
        var c = CaretTiming(style: .solid)
        c.moved(to: .zero, at: 0)
        #expect(stride(from: 0, to: 5, by: 0.1).allSatisfy { c.opacity(at: $0) == 1 })
        #expect(!c.isAnimating(at: 3))
    }

    @Test func reduceMotionBlinksWithoutFadeOrGlide() {
        var c = CaretTiming(style: .smooth, reduceMotion: true)
        c.moved(to: .zero, at: 0)
        c.moved(to: CGPoint(x: 100, y: 0), at: 1)
        #expect(c.position(at: 1) == CGPoint(x: 100, y: 0), "jumps immediately")
        let samples = stride(from: 1.5, to: 4, by: 0.05).map { c.opacity(at: $0) }
        #expect(Set(samples) == [0, 1])
    }

    @Test func glideEasesOutAndLands() {
        var c = CaretTiming(style: .smooth)
        c.moved(to: .zero, at: 0)              // first placement: no glide
        #expect(c.position(at: 0) == .zero)
        c.moved(to: CGPoint(x: 100, y: 0), at: 1)
        #expect(c.position(at: 1).x == 0)
        let mid = c.position(at: 1 + c.glideDuration / 2).x
        #expect(mid > 50, "ease-out covers more than half the distance at half time (got \(mid))")
        #expect(c.position(at: 1 + c.glideDuration).x == 100)
        #expect(c.position(at: 5).x == 100)
        #expect(c.glideDuration <= 0.09)
    }

    @Test func rapidMovesChainFromCurrentDrawnPosition() {
        var c = CaretTiming(style: .smooth)
        c.moved(to: .zero, at: 0)
        c.moved(to: CGPoint(x: 100, y: 0), at: 1)
        let t = 1 + c.glideDuration / 2
        let drawn = c.position(at: t)
        c.moved(to: CGPoint(x: 200, y: 0), at: t)
        #expect(c.position(at: t) == drawn, "no snap when retargeting mid-glide")
        #expect(c.position(at: t + c.glideDuration).x == 200)
    }

    @Test func immediateMoveSkipsGlide() {
        var c = CaretTiming(style: .smooth)
        c.moved(to: .zero, at: 0)
        c.moved(to: CGPoint(x: 0, y: 5000), at: 1, immediate: true)
        #expect(c.position(at: 1).y == 5000)
    }

    @Test func easeOutCurve() {
        #expect(CaretTiming.easeOut(0) == 0)
        #expect(CaretTiming.easeOut(1) == 1)
        #expect(CaretTiming.easeOut(2) == 1)
        #expect(CaretTiming.easeOut(0.5) == 0.875)
    }

    @Test func typingFadePolicy() {
        let p = TypingFadePolicy()
        #expect(p.shouldFade(lineCount: 100, utf16Length: 5000, insertedLength: 1))
        #expect(!p.shouldFade(lineCount: 6000, utf16Length: 5000, insertedLength: 1), "large files skip the fade")
        #expect(!p.shouldFade(lineCount: 10, utf16Length: 600_000, insertedLength: 1))
        #expect(!p.shouldFade(lineCount: 10, utf16Length: 100, insertedLength: 500), "pastes appear instantly")
        #expect(!TypingFadePolicy(enabled: true, reduceMotion: true).shouldFade(lineCount: 1, utf16Length: 1, insertedLength: 1))
        #expect(p.alpha(insertedAt: 0, time: 0) > 0.3, "never invisible in the frame it is typed")
        #expect(p.alpha(insertedAt: 0, time: p.duration) == 1)
    }
}
