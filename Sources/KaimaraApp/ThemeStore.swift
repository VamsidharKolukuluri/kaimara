import AppKit
import SwiftUI
import Themes

extension NSColor {
    convenience init(hex: String) {
        let c = RGBA(hex: hex) ?? RGBA(r: 1, g: 0, b: 1)
        self.init(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
    }
}

/// Resolved colours of the active theme, ready for AppKit and SwiftUI.
struct Palette {
    let theme: Theme
    let background, sidebar, panel, text, secondaryText, accent, selection, caret, lineHighlight, separator: NSColor
    let diffAdded, diffRemoved, flash: NSColor
    let lanes: [NSColor]
    private let syntax: [String: NSColor]

    init(_ t: Theme) {
        theme = t
        background = NSColor(hex: t.ui.background); sidebar = NSColor(hex: t.ui.sidebar); panel = NSColor(hex: t.ui.panel)
        text = NSColor(hex: t.ui.text); secondaryText = NSColor(hex: t.ui.secondaryText); accent = NSColor(hex: t.ui.accent)
        selection = NSColor(hex: t.ui.selection); caret = NSColor(hex: t.ui.caret); lineHighlight = NSColor(hex: t.ui.lineHighlight)
        separator = NSColor(hex: t.ui.separator); diffAdded = NSColor(hex: t.ui.diffAdded); diffRemoved = NSColor(hex: t.ui.diffRemoved)
        flash = NSColor(hex: t.ui.flash)
        lanes = t.lanes.map(NSColor.init(hex:))
        var s: [String: NSColor] = [:]
        for k in ["keyword", "string", "comment", "number", "constant", "type", "function", "property", "attribute", "operator"] {
            if let h = t.syntaxColor(k) { s[k] = NSColor(hex: h) }
        }
        syntax = s
    }

    func syntaxColor(_ kind: String) -> NSColor { syntax[kind] ?? text }
    func lane(_ i: Int) -> NSColor { lanes.isEmpty ? accent : lanes[i % lanes.count] }
}

extension Palette {
    var bg: Color { Color(nsColor: background) }
    var fg: Color { Color(nsColor: text) }
    var dim: Color { Color(nsColor: secondaryText) }
    var tint: Color { Color(nsColor: accent) }
    var hairline: Color { Color(nsColor: separator) }
    var panelBG: Color { Color(nsColor: panel) }
}

/// Picks the light or dark theme following the system appearance.
@MainActor
final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()

    @AppStorage("theme.light") var lightID = ThemeLibrary.defaultLightID { didSet { refresh() } }
    @AppStorage("theme.dark") var darkID = ThemeLibrary.defaultDarkID { didSet { refresh() } }
    @AppStorage("theme.glow") var glow = false { didSet { refresh() } }

    /// Theme previewed from the palette (not persisted until chosen).
    var previewID: String? { didSet { refresh() } }

    @Published private(set) var palette: Palette
    @Published private(set) var isDark: Bool

    private var observation: NSKeyValueObservation?

    private init() {
        let dark = NSApp?.effectiveAppearance.isDark ?? false
        isDark = dark
        palette = Palette(ThemeLibrary.theme(id: dark ? ThemeLibrary.defaultDarkID : ThemeLibrary.defaultLightID) ?? ThemeLibrary.bundled[0])
        refresh()
    }

    func startObserving() {
        observation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] app, _ in
            let dark = app.effectiveAppearance.isDark
            Task { @MainActor in
                guard let self, self.isDark != dark else { return }
                self.isDark = dark
                self.refresh()
            }
        }
        isDark = NSApp.effectiveAppearance.isDark
        refresh()
    }

    var glowEnabled: Bool { glow && palette.theme.effects?.glow == true }

    private func refresh() {
        let id = previewID ?? (isDark ? darkID : lightID)
        let t = ThemeLibrary.theme(id: id) ?? ThemeLibrary.theme(id: isDark ? ThemeLibrary.defaultDarkID : ThemeLibrary.defaultLightID)!
        if palette.theme != t { palette = Palette(t) }
        else { objectWillChange.send() }
    }

    /// Applying a theme sets it for its own appearance (light or dark).
    func choose(_ theme: Theme) {
        previewID = nil
        if theme.appearance == .dark { darkID = theme.id } else { lightID = theme.id }
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}
