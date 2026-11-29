import Foundation
import Testing
@testable import EditorCore

@Suite("FocusTimer")
struct FocusTimerTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func runsPausesAndResumes() {
        var t = FocusTimer()
        #expect(t.remaining(at: t0) == 25 * 60)
        t.start(at: t0)
        #expect(t.remaining(at: t0 + 60) == 24 * 60)
        t.pause(at: t0 + 60)
        #expect(t.remaining(at: t0 + 600) == 24 * 60)
        t.start(at: t0 + 600)
        #expect(t.remaining(at: t0 + 660) == 23 * 60)
        #expect(abs(t.progress(at: t0 + 660) - 2.0 / 25) < 1e-9)
    }

    @Test func focusEndsIntoABreakThenWaits() {
        var t = FocusTimer()
        t.start(at: t0)
        #expect(t.tick(at: t0 + 100) == nil)
        let f = t.tick(at: t0 + 25 * 60 + 3)
        #expect(f == .init(phase: .focus, next: .shortBreak, nextStarted: true))
        #expect(t.completed == 1)
        // The break is timed from the end of focus, not from the late tick.
        #expect(t.remaining(at: t0 + 25 * 60 + 3) == 5 * 60 - 3)
        let b = t.tick(at: t0 + 30 * 60)
        #expect(b == .init(phase: .shortBreak, next: .focus, nextStarted: false))
        #expect(t.isIdle && t.phase == .focus)
    }

    @Test func longBreakAfterFour() {
        var t = FocusTimer()
        var now = t0
        var breaks: [FocusTimer.Phase] = []
        for _ in 0..<4 {
            t.start(at: now)
            now += 25 * 60
            if let f = t.tick(at: now) { breaks.append(f.next) }
            now += t.settings.duration(t.phase)
            _ = t.tick(at: now)
        }
        #expect(breaks == [.shortBreak, .shortBreak, .shortBreak, .longBreak])
        #expect(t.sessionsToday(at: now) == 4)
    }

    @Test func skipDoesNotCount() {
        var t = FocusTimer()
        t.start(at: t0)
        let f = t.skip(at: t0 + 10)
        #expect(f.next == .shortBreak && t.completed == 0)
        t.resetAll()
        #expect(t.phase == .focus && t.isIdle)
    }

    @Test func survivesEncoding() throws {
        var t = FocusTimer()
        t.start(at: t0)
        let back = try JSONDecoder().decode(FocusTimer.self, from: JSONEncoder().encode(t))
        #expect(back == t)
        #expect(back.remaining(at: t0 + 60) == 24 * 60)
    }

    @Test func formats() {
        #expect(FocusTimer.format(25 * 60) == "25:00")
        #expect(FocusTimer.format(59.2) == "01:00")
        #expect(FocusTimer.format(3720) == "1:02:00")
    }
}
