import AppKit
import SwiftUI

/// Sizes of the window's panels, dragged by their dividers and remembered.
@MainActor
final class PanelLayout: ObservableObject {
    static let shared = PanelLayout()
    static let sidebarRange: ClosedRange<CGFloat> = 170...520
    static let rightRange: ClosedRange<CGFloat> = 280...760
    static let splitRange: ClosedRange<CGFloat> = 0.2...0.8
    /// The Debug panel draws a diagram, so it has its own, wider size.
    static let debugRange: ClosedRange<CGFloat> = 400...1100
    /// The least width left to the editor when panels are open.
    static let minEditor: CGFloat = 460

    /// The scripted checks use the default sizes, whatever the user has dragged theirs to, and leave those alone.
    private static let fixed = ProcessInfo.processInfo.environment["KAIMARA_BENCH"] != nil

    @Published var sidebarWidth: CGFloat = PanelLayout.load("layout.sidebar", 240, sidebarRange) {
        didSet { if !Self.fixed { UserDefaults.standard.set(Double(sidebarWidth), forKey: "layout.sidebar") } }
    }
    @Published var rightWidth: CGFloat = PanelLayout.load("layout.right", 340, rightRange) {
        didSet { if !Self.fixed { UserDefaults.standard.set(Double(rightWidth), forKey: "layout.right") } }
    }
    @Published var debugWidth: CGFloat = PanelLayout.load("layout.debug", 620, debugRange) {
        didSet { if !Self.fixed { UserDefaults.standard.set(Double(debugWidth), forKey: "layout.debug") } }
    }
    /// The editor's share of a source | preview split (Markdown, LaTeX).
    @Published var splitRatio: CGFloat = PanelLayout.load("layout.split", 0.5, splitRange) {
        didSet { if !Self.fixed { UserDefaults.standard.set(Double(splitRatio), forKey: "layout.split") } }
    }

    private static func load(_ key: String, _ fallback: CGFloat, _ range: ClosedRange<CGFloat>) -> CGFloat {
        if fixed, ProcessInfo.processInfo.environment["KAIMARA_BENCH_LAYOUT"] != "user" { return fallback }
        let v = UserDefaults.standard.double(forKey: key)
        return v == 0 ? fallback : min(max(CGFloat(v), range.lowerBound), range.upperBound)
    }
}

/// A 1-pt divider line with a wider invisible grip: drag to resize, double-click
/// to reset. `axis` is the direction the divider moves (horizontal: a vertical line).
struct ResizeDivider: View {
    enum Axis { case horizontal, vertical }
    var axis: Axis = .horizontal
    /// Called with the drag distance since the drag began (points).
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    var onReset: () -> Void = {}
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false
    @State private var dragging = false

    var body: some View {
        let p = theme.palette
        let active = hover || dragging
        Rectangle()
            .fill(active ? p.tint.opacity(0.55) : p.hairline)
            .frame(width: axis == .horizontal ? (active ? 2 : 1) : nil, height: axis == .vertical ? (active ? 2 : 1) : nil)
            .overlay(
                Color.clear
                    .frame(width: axis == .horizontal ? 9 : nil, height: axis == .vertical ? 9 : nil)
                    .contentShape(Rectangle())
                    .onHover { h in
                        hover = h
                        if h { (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { g in
                            dragging = true
                            onDrag(axis == .horizontal ? g.translation.width : g.translation.height)
                        }
                        .onEnded { _ in dragging = false; onEnd() })
                    .onTapGesture(count: 2) { withAnimation(Motion.panel) { onReset() } }
            )
            .animation(Motion.quick, value: active)
            .zIndex(1)
            .help("Drag to resize; double-click to reset")
    }
}

/// Source | preview, split at the remembered ratio, with a draggable divider.
struct ResizableSplit<Leading: View, Trailing: View>: View {
    let showLeading: Bool
    let showTrailing: Bool
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @ObservedObject private var layout = PanelLayout.shared
    @State private var start: CGFloat?

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                // One branch per pane, so the editor keeps its identity (scroll,
                // selection, focus) when the mode changes.
                let both = showLeading && showTrailing
                if showLeading {
                    leading().frame(width: both ? max(120, (geo.size.width - 1) * layout.splitRatio) : nil)
                }
                if both {
                    ResizeDivider(onDrag: { d in
                        if start == nil { start = layout.splitRatio }
                        let r = (start ?? 0.5) + d / max(1, geo.size.width)
                        layout.splitRatio = clamp(r, PanelLayout.splitRange)
                    }, onEnd: { start = nil }, onReset: { layout.splitRatio = 0.5 })
                }
                if showTrailing {
                    trailing().frame(maxWidth: .infinity)
                }
            }
        }
    }
}
