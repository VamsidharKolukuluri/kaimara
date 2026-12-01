import AppKit
import EditorCore
import SwiftUI
import UserNotifications

/// The app-wide Pomodoro timer: saved across launches, ticking only while it
/// runs; a soft chime, a notification and a dock bounce when a phase ends.
@MainActor
final class FocusTimerModel: ObservableObject {
    static let shared = FocusTimerModel()
    @Published private(set) var timer: FocusTimer
    /// The last phase that ended (shown briefly in the status bar).
    @Published private(set) var justFinished: FocusTimer.Finished?
    @Published var sound = FocusTimerModel.flag("focus.sound") { didSet { UserDefaults.standard.set(sound, forKey: "focus.sound") } }
    @Published var showClock = FocusTimerModel.flag("statusbar.clock") { didSet { UserDefaults.standard.set(showClock, forKey: "statusbar.clock") } }
    @Published var showTimer = FocusTimerModel.flag("statusbar.focus") { didSet { UserDefaults.standard.set(showTimer, forKey: "statusbar.focus") } }
    private static func flag(_ key: String) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    private var ticker: Timer?
    private static let key = "focus.timer"

    private init() {
        if let d = UserDefaults.standard.data(forKey: Self.key), let t = try? JSONDecoder().decode(FocusTimer.self, from: d) {
            timer = t
        } else {
            timer = FocusTimer()
        }
        // A phase that ended while the app was closed: move on quietly.
        _ = timer.tick(at: Date())
        syncTicker()
    }

    var settings: FocusTimer.Settings {
        get { timer.settings }
        set { timer.settings = newValue; save() }
    }

    func toggle() { timer.toggle(at: Date()); changed() }
    func start() { timer.start(at: Date()); changed() }
    func pause() { timer.pause(at: Date()); changed() }
    func reset() { timer.reset(); changed() }
    func resetAll() { timer.resetAll(); changed() }
    func skip() { timer.skip(at: Date()); changed() }
    func select(_ p: FocusTimer.Phase) { timer.select(p); changed() }

    private func changed() {
        justFinished = nil
        save()
        syncTicker()
        if timer.isRunning { requestNotifications() }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(timer) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    private func syncTicker() {
        if timer.isRunning, ticker == nil {
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            t.tolerance = 0.2
            RunLoop.main.add(t, forMode: .common)
            ticker = t
        } else if !timer.isRunning {
            ticker?.invalidate(); ticker = nil
        }
    }

    private func tick() {
        guard let f = timer.tick(at: Date()) else { return }
        save()
        syncTicker()
        announce(f)
    }

    private func announce(_ f: FocusTimer.Finished) {
        withAnimation(Motion.fade) { justFinished = f }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if self?.justFinished == f { withAnimation(Motion.fade) { self?.justFinished = nil } }
        }
        if sound { NSSound(named: f.phase == .focus ? "Glass" : "Purr")?.play() }
        NSApp.requestUserAttention(.informationalRequest)
        guard Bundle.main.bundleIdentifier != nil else { return }
        let c = UNMutableNotificationContent()
        c.title = f.phase == .focus ? "Focus session done" : "\(f.phase.title) over"
        c.body = f.phase == .focus
            ? (f.nextStarted ? "Take \(minutes(f.next)) — the break has started." : "Time for a \(f.next.title.lowercased()).")
            : (f.nextStarted ? "The next focus session has started." : "Ready for the next focus session?")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    private func minutes(_ p: FocusTimer.Phase) -> String {
        "\(Int(timer.settings.duration(p) / 60)) minutes"
    }

    private var askedForNotifications = false
    private func requestNotifications() {
        guard !askedForNotifications, Bundle.main.bundleIdentifier != nil else { return }
        askedForNotifications = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
}

// MARK: Status bar

/// The Pomodoro chip in the status bar: remaining time with a thin ring;
/// a click opens the timer.
struct FocusChip: View {
    @ObservedObject var model = FocusTimerModel.shared
    @EnvironmentObject var theme: ThemeStore
    @State private var open = false
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        let t = model.timer
        Button { open.toggle() } label: {
            HStack(spacing: 5) {
                if t.isIdle && model.justFinished == nil {
                    Image(systemName: "timer").font(.system(size: 10.5, weight: .medium))
                    if hover { Text("Focus").transition(.opacity) }
                } else {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        HStack(spacing: 5) {
                            FocusRing(progress: t.progress(at: ctx.date), color: ringColor(t.phase, p), width: 1.6)
                                .frame(width: 10, height: 10)
                            if let f = model.justFinished, t.isIdle {
                                Text(f.phase == .focus ? "Break time" : "Back to focus")
                            } else {
                                Text(FocusTimer.format(t.remaining(at: ctx.date))).monospacedDigit()
                                if t.phase.isBreak { Text(t.phase == .longBreak ? "long break" : "break").foregroundStyle(p.dim.opacity(0.7)) }
                            }
                            if t.isPaused { Image(systemName: "pause.fill").font(.system(size: 7.5)) }
                        }
                    }
                }
            }
            .foregroundStyle(t.isRunning ? p.fg.opacity(0.8) : (hover ? p.fg.opacity(0.8) : p.dim.opacity(0.85)))
            .padding(.horizontal, 6).frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5).fill(p.fg.opacity(hover ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(Motion.quick) { hover = h } }
        .help(t.isRunning ? "\(t.phase.title): click to pause or change" : "Pomodoro focus timer")
        .popover(isPresented: $open, arrowEdge: .top) { FocusPanel(model: model).environmentObject(theme) }
        .contextMenu {
            Button(t.isRunning ? "Pause" : "Start") { model.toggle() }
            Button("Reset") { model.reset() }
            Divider()
            Button("Hide Focus Timer") { model.showTimer = false }
        }
    }
}

func ringColor(_ phase: FocusTimer.Phase, _ p: Palette) -> Color {
    phase == .focus ? p.tint : Color(nsColor: p.lane(3))
}

/// The time of day in the status bar; the date on hover.
struct ClockLabel: View {
    @ObservedObject var model = FocusTimerModel.shared

    var body: some View {
        TimelineView(.everyMinute) { ctx in
            Text(ctx.date.formatted(date: .omitted, time: .shortened))
                .monospacedDigit()
                .help(ctx.date.formatted(date: .complete, time: .omitted))
        }
        .contextMenu { Button("Hide Clock") { model.showClock = false } }
    }
}

struct FocusRing: View {
    let progress: Double
    let color: Color
    var width: CGFloat = 3

    var body: some View {
        ZStack {
            Circle().stroke(color.opacity(0.18), lineWidth: width)
            Circle().trim(from: 0, to: max(0.001, progress))
                .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}

// MARK: The timer panel

struct FocusPanel: View {
    @ObservedObject var model: FocusTimerModel
    @EnvironmentObject var theme: ThemeStore
    @State private var showSettings = false

    var body: some View {
        let p = theme.palette
        let t = model.timer
        VStack(spacing: 14) {
            QuietSegments(options: FocusTimer.Phase.allCases.map { .init($0, title: $0.title) },
                          selection: Binding(get: { t.phase }, set: { model.select($0) }))
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                ZStack {
                    FocusRing(progress: t.progress(at: ctx.date), color: ringColor(t.phase, p), width: 4)
                    VStack(spacing: 2) {
                        Text(FocusTimer.format(t.remaining(at: ctx.date)))
                            .font(.system(size: 30, weight: .light, design: .rounded)).monospacedDigit()
                            .foregroundStyle(p.fg)
                            .contentTransition(.numericText(countsDown: true))
                        Text(t.isRunning ? t.phase.title : (t.isPaused ? "Paused" : "Ready"))
                            .font(.system(size: 11)).foregroundStyle(p.dim)
                    }
                }
                .frame(width: 140, height: 140)
                .animation(Motion.quick, value: t.progress(at: ctx.date))
            }
            HStack(spacing: 8) {
                QuietButton(symbol: "arrow.counterclockwise", help: "Reset this phase") { model.reset() }
                Button { model.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: t.isRunning ? "pause.fill" : "play.fill").font(.system(size: 10))
                        Text(t.isRunning ? "Pause" : (t.isPaused ? "Resume" : "Start")).font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(p.bg)
                    .padding(.horizontal, 16).frame(height: 28)
                    .background(Capsule().fill(ringColor(t.phase, p)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])
                QuietButton(symbol: "forward.end", help: "Skip to the next phase") { model.skip() }
            }
            sessionDots
            Rectangle().fill(p.hairline).frame(height: 1)
            Button { withAnimation(Motion.quick) { showSettings.toggle() } } label: {
                HStack {
                    Text("Settings").font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(showSettings ? 90 : 0))
                }
                .foregroundStyle(p.dim).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showSettings { settings.transition(.opacity) }
        }
        .padding(16)
        .frame(width: 270)
        .background(p.panelBG)
    }

    private var sessionDots: some View {
        let p = theme.palette
        let t = model.timer
        let every = max(1, t.settings.longBreakEvery)
        let inCycle = t.completed % every
        return HStack(spacing: 6) {
            ForEach(0..<every, id: \.self) { i in
                Circle().fill(i < inCycle ? p.tint : p.fg.opacity(0.12)).frame(width: 6, height: 6)
            }
            Text("\(t.sessionsToday(at: Date())) today").font(.system(size: 11)).foregroundStyle(p.dim).padding(.leading, 4)
        }
        .help("Focus sessions in this round; a long break after \(every)")
    }

    private var settings: some View {
        VStack(spacing: 8) {
            minutesRow("Focus", \.focus, range: 5...120, step: 5)
            minutesRow("Short break", \.shortBreak, range: 1...30, step: 1)
            minutesRow("Long break", \.longBreak, range: 5...60, step: 5)
            stepperRow("Long break every", value: model.settings.longBreakEvery, unit: "sessions") { d in
                model.settings.longBreakEvery = min(8, max(2, model.settings.longBreakEvery + d))
            }
            HStack(spacing: 6) {
                QuietToggleChip(title: "Auto breaks", symbol: "cup.and.saucer",
                                isOn: Binding(get: { model.settings.autoStartBreaks }, set: { model.settings.autoStartBreaks = $0 }))
                QuietToggleChip(title: "Auto focus", symbol: "scope",
                                isOn: Binding(get: { model.settings.autoStartFocus }, set: { model.settings.autoStartFocus = $0 }))
            }
            HStack(spacing: 6) {
                QuietToggleChip(title: "Sound", symbol: "speaker.wave.2", isOn: $model.sound)
                QuietToggleChip(title: "Clock", symbol: "clock", isOn: $model.showClock)
                Spacer()
            }
        }
    }

    private func minutesRow(_ label: String, _ key: WritableKeyPath<FocusTimer.Settings, TimeInterval>,
                            range: ClosedRange<Int>, step: Int) -> some View {
        let m = Int(model.settings[keyPath: key] / 60)
        return stepperRow(label, value: m, unit: "min") { d in
            let v = min(range.upperBound, max(range.lowerBound, m + d * step))
            model.settings[keyPath: key] = TimeInterval(v * 60)
        }
    }

    private func stepperRow(_ label: String, value: Int, unit: String, change: @escaping (Int) -> Void) -> some View {
        let p = theme.palette
        return HStack(spacing: 4) {
            Text(label).font(.system(size: 11.5)).foregroundStyle(p.fg.opacity(0.85))
            Spacer()
            QuietButton(symbol: "minus") { change(-1) }
            Text("\(value) \(unit)").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(p.fg)
                .frame(minWidth: 62)
            QuietButton(symbol: "plus") { change(1) }
        }
    }
}
