import SwiftUI
import Tracing

/// Trace mode of the Debug panel: record the run, then walk it. Controls
/// and a scrubber on top, what the program reads as input, and the diagram
/// of the stack and heap at the step shown.
struct TracePanel: View {
    @ObservedObject var ws: WorkspaceModel
    @ObservedObject var trace: TraceModel
    @EnvironmentObject var theme: ThemeStore
    @State private var showInput = false

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            controls.padding(.horizontal, 12).padding(.bottom, 4)
            transport.padding(.leading, 10).padding(.trailing, 16).padding(.bottom, 8)
            notes.padding(.horizontal, 16)
            if showInput || !trace.input.isEmpty { inputBox.padding(.horizontal, 12).padding(.bottom, 10) }
            Rectangle().fill(p.hairline).frame(height: 1)
            ZStack {
                TraceWebHost(web: trace.web, palette: p)
                    .opacity(trace.phase == .loaded ? (trace.stale ? 0.55 : 1) : 0)
                    .allowsHitTesting(trace.phase == .loaded)
                switch trace.phase {
                case .empty: intro
                case .tracing: VStack(spacing: 10) { QuietSpinner(); Text("Running the program and recording every step…").font(.system(size: 12)).foregroundStyle(p.dim) }
                case .failed(let failure): failureView(failure)
                case .loaded: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(Motion.quick, value: trace.stale)
        }
    }

    // MARK: Controls

    /// Trace, and what shapes it: the program's input and live re-tracing.
    private var controls: some View {
        let language = trace.activeLanguage
        return HStack(spacing: 6) {
            QuietButton(title: trace.trace == nil ? "Trace" : "Trace Again", symbol: "point.topleft.down.to.point.bottomright.curvepath",
                        help: language == nil ? "Open a Python, C, C++ or Java file to trace it" : "Run the file and record every step  ⇧⌘T") { trace.start() }
                .disabled(language == nil || trace.phase == .tracing)
                .opacity(language == nil ? 0.4 : 1)
            Spacer(minLength: 6)
            QuietToggleChip(title: "Input", symbol: "keyboard", isOn: Binding(get: { showInput || !trace.input.isEmpty }, set: { showInput = $0; if !$0 { trace.input = "" } }))
                .help("What the program reads from the keyboard")
            QuietToggleChip(title: "Live", symbol: "bolt", isOn: $trace.live)
                .help("Trace again a moment after you stop typing, staying on the same step")
        }
    }

    /// Moving through the recorded run: step buttons, where you are, and the scrubber.
    private var transport: some View {
        let loaded = trace.phase == .loaded
        return HStack(spacing: 2) {
            DebugControl(symbol: "backward.end.fill", help: "First step", enabled: loaded && trace.step > 0) { trace.go(to: 0) }
            DebugControl(symbol: "chevron.left", help: "Previous step  ⌥⌘←", enabled: loaded && trace.step > 0) { trace.previous() }
            DebugControl(symbol: "chevron.right", help: "Next step  ⌥⌘→", enabled: loaded && trace.step < trace.count - 1, prominent: true) { trace.next() }
            DebugControl(symbol: trace.playing ? "pause.fill" : "play.fill", help: trace.playing ? "Pause" : "Play through the steps", enabled: loaded) { trace.playing.toggle() }
            TraceScrubber(step: trace.step, count: max(1, trace.count), crashAtEnd: trace.trace?.steps.last?.crash ?? false) { trace.go(to: $0) }
                .padding(.leading, 8)
                .opacity(loaded ? 1 : 0.35).allowsHitTesting(loaded)
            Text(loaded ? "\(trace.step + 1) / \(trace.count)" : "–")
                .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(theme.palette.dim)
                .frame(minWidth: 54, alignment: .trailing)
                .help("Steps are lines executed so far")
        }
    }

    private var inputBox: some View {
        let p = theme.palette
        return VStack(alignment: .leading, spacing: 4) {
            Text("Input: what the program reads with \(trace.activeLanguage?.inputName ?? "its input")")
                .font(.system(size: 11)).foregroundStyle(p.dim).padding(.leading, 4)
            TextEditor(text: $trace.input)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .foregroundStyle(p.fg)
                .padding(.horizontal, 6).padding(.vertical, 5)
                .frame(height: 58)
                .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.045)))
        }
    }

    // MARK: Notes

    @ViewBuilder private var notes: some View {
        let p = theme.palette
        if let error = trace.compileNote {
            note(error.split(separator: "\n").prefix(3).joined(separator: "\n"), color: Color(nsColor: p.lane(4)), mono: true)
        } else if trace.phase == .loaded, trace.stale {
            note(trace.refreshing ? "Tracing the new text…" : trace.live ? "Edited: tracing again when you pause." : "Edited since this trace. Trace Again to catch up.", color: p.dim)
        } else if trace.phase == .loaded, trace.trace?.truncated == true, trace.step == trace.count - 1 {
            note("The trace stops here: the run is longer than \(trace.count) steps. A smaller input gives a complete one.", color: p.dim)
        }
    }

    private func note(_ text: String, color: Color, mono: Bool = false) -> some View {
        Text(text).font(.system(size: 11.5, design: mono ? .monospaced : .default)).foregroundStyle(color)
            .lineLimit(4).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
    }

    private var intro: some View {
        let p = theme.palette
        let language = trace.activeLanguage
        return VStack(spacing: 12) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").font(.system(size: 22, weight: .light)).foregroundStyle(p.dim)
            Text(language == nil
                 ? "Open a Python, C, C++ or Java file to trace it."
                 : "Trace runs the file and records every line it executes. Then step through it, forwards and backwards, and see each variable, each object on the heap and what points at what.")
                .font(.system(size: 12)).foregroundStyle(p.dim).multilineTextAlignment(.center).lineSpacing(2)
                .frame(maxWidth: 340)
            if language != nil {
                Text("Click beside a line number to jump to where that line runs.")
                    .font(.system(size: 11.5)).foregroundStyle(p.dim.opacity(0.8)).multilineTextAlignment(.center)
            }
        }
        .padding(24)
    }

    private func failureView(_ failure: TraceFailure) -> some View {
        let p = theme.palette
        let title: String = switch failure.stage {
        case "compile": "The program doesn't compile yet"
        case "timeout": "The program took too long"
        case "setup": "Something is missing"
        default: "The trace failed"
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.fg)
                Text(failure.message)
                    .font(.system(size: 11.5, design: failure.stage == "compile" || failure.stage == "tracer" ? .monospaced : .default))
                    .foregroundStyle(failure.stage == "setup" || failure.stage == "timeout" ? p.dim : Color(nsColor: p.lane(4)))
                    .textSelection(.enabled).lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
    }
}

/// The steps of a trace as a track: drag or click to move through time.
struct TraceScrubber: View {
    let step: Int
    let count: Int
    let crashAtEnd: Bool
    let go: (Int) -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false
    @State private var dragging = false

    var body: some View {
        let p = theme.palette
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let fraction = count > 1 ? CGFloat(step) / CGFloat(count - 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(p.fg.opacity(0.08)).frame(height: 4)
                Capsule().fill(p.tint.opacity(0.75)).frame(width: max(4, w * fraction), height: 4)
                if crashAtEnd {
                    Circle().fill(Color(nsColor: p.lane(4))).frame(width: 6, height: 6).offset(x: w - 6)
                }
                Circle().fill(p.tint)
                    .frame(width: hover || dragging ? 12 : 9, height: hover || dragging ? 12 : 9)
                    .offset(x: min(max(0, w * fraction - 5), w - 10))
            }
            .frame(height: 16)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    dragging = true
                    go(Int((min(max(0, g.location.x / w), 1) * CGFloat(max(0, count - 1))).rounded()))
                }
                .onEnded { _ in dragging = false })
            .onHover { hover = $0 }
            .animation(Motion.quick, value: hover)
        }
        .frame(height: 16)
        .help("Drag through the steps")
    }
}

/// A small quiet activity ring.
struct QuietSpinner: View {
    @EnvironmentObject var theme: ThemeStore
    @State private var turning = false
    var body: some View {
        Circle().trim(from: 0.1, to: 0.85)
            .stroke(theme.palette.dim, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            .frame(width: 16, height: 16)
            .rotationEffect(.degrees(turning ? 360 : 0))
            .animation(Motion.reduce ? nil : .linear(duration: 0.9).repeatForever(autoreverses: false), value: turning)
            .onAppear { turning = true }
    }
}
