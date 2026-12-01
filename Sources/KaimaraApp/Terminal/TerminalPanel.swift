import AppKit
import SwiftTerm
import SwiftUI

/// The terminal panel under the editor: a slim tab strip and the active
/// terminal. Drag its top edge to resize; ⌃` shows, focuses and hides it.
struct TerminalPanel: View {
    @ObservedObject var terminal: TerminalModel
    let editor: () -> NSView?
    @EnvironmentObject var theme: ThemeStore
    @State private var dragStart: CGFloat?

    var body: some View {
        let p = theme.palette
        if terminal.visible {
            VStack(spacing: 0) {
                ResizeDivider(axis: .vertical, onDrag: { d in
                    if dragStart == nil { dragStart = terminal.height }
                    terminal.height = min(max(90, (dragStart ?? 220) - d), 900)
                }, onEnd: { dragStart = nil }, onReset: { terminal.height = 220 })
                header(p)
                TerminalHost(terminal: terminal, palette: p)
                    .padding(.leading, 10).padding(.trailing, 4).padding(.bottom, 4)
            }
            .frame(height: terminal.height)
            .background(p.bg)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func header(_ p: Palette) -> some View {
        HStack(spacing: 4) {
            ForEach(terminal.tabs) { tab in
                TerminalTabButton(tab: tab, active: tab.id == terminal.activeID,
                                  select: { terminal.select(tab) },
                                  close: { terminal.close(tab) },
                                  stop: { tab.kind == .run ? terminal.stopRun() : tab.kind == .debug ? terminal.onStopDebug?() : terminal.stopAgentCommand() })
            }
            IconButton(symbol: "plus", help: "New Terminal (⌃⇧`)") { terminal.newShell(); terminal.focusSoon() }
            Spacer()
            IconButton(symbol: "chevron.down", help: "Hide Terminal (⌃`)") { terminal.hide(editor: editor()) }
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
    }
}

private struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10.5, weight: .medium))
                .frame(width: 22, height: 20)
                .foregroundStyle(hover ? theme.palette.fg : theme.palette.dim)
                .background(RoundedRectangle(cornerRadius: 5).fill(theme.palette.fg.opacity(hover ? 0.07 : 0)))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

private struct TerminalTabButton: View {
    @ObservedObject var tab: TerminalTab
    let active: Bool
    let select: () -> Void
    let close: () -> Void
    let stop: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 5) {
            if tab.kind == .agent {
                Image(systemName: "sparkle").font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(p.tint)
                    .symbolEffect(.pulse, isActive: tab.running)
            } else if tab.kind == .debug {
                Image(systemName: "ladybug").font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(tab.running ? p.tint : p.dim)
            } else if tab.kind == .run {
                Image(systemName: "play.fill").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(tab.running ? p.tint : p.dim)
                    .symbolEffect(.pulse, isActive: tab.running)
            } else {
                Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold)).foregroundStyle(p.dim)
            }
            Text(tab.title).font(.system(size: 11.5, weight: active ? .medium : .regular))
                .foregroundStyle(active ? p.fg : p.dim)
                .lineLimit(1)
            if tab.kind != .shell && tab.running {
                Button(action: stop) {
                    Image(systemName: "stop.fill").font(.system(size: 7.5)).foregroundStyle(p.dim)
                        .frame(width: 14, height: 14)
                        .background(Circle().fill(p.fg.opacity(0.08)))
                }
                .buttonStyle(.plain).help(tab.kind == .run ? "Stop the program (⌘.)" : tab.kind == .debug ? "Stop debugging (⇧F5)" : "Stop the command")
            } else {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 7.5, weight: .bold)).foregroundStyle(p.dim)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .opacity(hover ? 1 : 0)
                .help(tab.kind == .agent ? "Close the Agent log" : tab.kind == .run ? "Close the Run output" : tab.kind == .debug ? "Close the Debug output" : "Close this terminal")
            }
        }
        .padding(.leading, 8).padding(.trailing, 4).frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(p.fg.opacity(active ? 0.075 : (hover ? 0.04 : 0))))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hover = $0 }
        .animation(Motion.quick, value: active)
    }
}

/// Hosts the active tab's terminal view; the others stay alive off screen.
struct TerminalHost: NSViewRepresentable {
    @ObservedObject var terminal: TerminalModel
    let palette: Palette

    func makeNSView(context: Context) -> NSView {
        let v = FlippedContainer()
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ container: NSView, context: Context) {
        terminal.apply(palette)
        container.layer?.backgroundColor = palette.background.cgColor
        let want = terminal.active?.view
        for sub in container.subviews where sub !== want { sub.removeFromSuperview() }
        if let want, want.superview !== container {
            want.frame = container.bounds
            want.autoresizingMask = [.width, .height]
            container.addSubview(want)
        }
    }
}

private final class FlippedContainer: NSView {
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        for s in subviews { s.frame = bounds }
    }
}
