import Foundation

/// A Pomodoro timer: focus sessions with short breaks between them and a
/// long break after every few. Pure state (time is passed in), so it can be
/// saved and restored across launches and tested without waiting.
public struct FocusTimer: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable, CaseIterable {
        case focus, shortBreak, longBreak
        public var title: String {
            switch self {
            case .focus: "Focus"
            case .shortBreak: "Short Break"
            case .longBreak: "Long Break"
            }
        }
        public var isBreak: Bool { self != .focus }
    }

    public struct Settings: Codable, Equatable, Sendable {
        public var focus: TimeInterval = 25 * 60
        public var shortBreak: TimeInterval = 5 * 60
        public var longBreak: TimeInterval = 15 * 60
        /// A long break after this many focus sessions.
        public var longBreakEvery = 4
        /// Breaks start by themselves when a focus session ends.
        public var autoStartBreaks = true
        /// The next focus session starts by itself when a break ends.
        public var autoStartFocus = false
        public init() {}
        public func duration(_ p: Phase) -> TimeInterval {
            switch p {
            case .focus: focus
            case .shortBreak: shortBreak
            case .longBreak: longBreak
            }
        }
    }

    public enum State: Codable, Equatable, Sendable {
        case idle
        case running(endsAt: Date)
        case paused(remaining: TimeInterval)
    }

    /// What happened at a tick.
    public struct Finished: Equatable, Sendable {
        public let phase: Phase
        public let next: Phase
        public let nextStarted: Bool
    }

    public var settings = Settings()
    public private(set) var phase: Phase = .focus
    public private(set) var state: State = .idle
    /// Focus sessions completed (counts toward the long break), and today's total.
    public private(set) var completed = 0
    public private(set) var completedToday = 0
    public private(set) var day: String = ""

    public init(settings: Settings = Settings()) { self.settings = settings }

    public var isRunning: Bool { if case .running = state { return true }; return false }
    public var isPaused: Bool { if case .paused = state { return true }; return false }
    public var isIdle: Bool { state == .idle }

    public func remaining(at now: Date) -> TimeInterval {
        switch state {
        case .idle: settings.duration(phase)
        case .running(let end): max(0, end.timeIntervalSince(now))
        case .paused(let r): r
        }
    }

    /// 0 at the start of the phase, 1 at its end.
    public func progress(at now: Date) -> Double {
        let d = settings.duration(phase)
        guard d > 0 else { return 0 }
        return min(1, max(0, 1 - remaining(at: now) / d))
    }

    public mutating func start(at now: Date) {
        switch state {
        case .idle: state = .running(endsAt: now.addingTimeInterval(settings.duration(phase)))
        case .paused(let r): state = .running(endsAt: now.addingTimeInterval(r))
        case .running: break
        }
    }

    public mutating func pause(at now: Date) {
        if case .running = state { state = .paused(remaining: remaining(at: now)) }
    }

    public mutating func toggle(at now: Date) { if isRunning { pause(at: now) } else { start(at: now) } }

    /// Back to the start of the current phase, stopped.
    public mutating func reset() { state = .idle }

    /// Back to a fresh focus session; the session count starts over.
    public mutating func resetAll() { state = .idle; phase = .focus; completed = 0 }

    public mutating func select(_ p: Phase) { phase = p; state = .idle }

    /// Ends the current phase early (a skipped focus session doesn't count).
    @discardableResult
    public mutating func skip(at now: Date) -> Finished { advance(at: now, counted: false) }

    /// Call periodically; returns what finished, if the running phase ended.
    public mutating func tick(at now: Date) -> Finished? {
        guard case .running(let end) = state, now >= end else { return nil }
        return advance(at: end, counted: true)
    }

    private mutating func advance(at now: Date, counted: Bool) -> Finished {
        let ended = phase
        if ended == .focus && counted {
            rollDay(now)
            completed += 1
            completedToday += 1
        }
        let next: Phase
        if ended == .focus {
            next = completed > 0 && completed % max(1, settings.longBreakEvery) == 0 && counted ? .longBreak : .shortBreak
        } else {
            next = .focus
        }
        phase = next
        let auto = next.isBreak ? settings.autoStartBreaks : settings.autoStartFocus
        state = auto ? .running(endsAt: now.addingTimeInterval(settings.duration(next))) : .idle
        return Finished(phase: ended, next: next, nextStarted: auto)
    }

    private mutating func rollDay(_ now: Date) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let d = f.string(from: now)
        if d != day { day = d; completedToday = 0 }
    }

    /// Today's count (0 when the last session was on another day).
    public func sessionsToday(at now: Date) -> Int {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: now) == day ? completedToday : 0
    }

    /// "24:59", or "1:02:00" past an hour.
    public static func format(_ t: TimeInterval) -> String {
        let s = Int(t.rounded(.up))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}
