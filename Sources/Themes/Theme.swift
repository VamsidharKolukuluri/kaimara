import Foundation

/// A colour theme loaded from a JSON data file in `Themes/`.
///
/// Colours are `#RRGGBB` or `#RRGGBBAA` strings. The app converts them to
/// `NSColor`; this module stays Foundation-only so it is unit-testable.
public struct Theme: Codable, Sendable, Equatable, Identifiable {
    public enum Appearance: String, Codable, Sendable { case light, dark }

    public struct UI: Codable, Sendable, Equatable {
        public var background: String
        public var sidebar: String
        public var panel: String
        public var text: String
        public var secondaryText: String
        public var accent: String
        public var selection: String
        public var caret: String
        public var lineHighlight: String
        public var separator: String
        public var diffAdded: String
        public var diffRemoved: String
        public var flash: String
    }

    public struct Syntax: Codable, Sendable, Equatable {
        public var keyword: String
        public var string: String
        public var comment: String
        public var number: String
        public var constant: String
        public var type: String
        public var function: String
        public var property: String
        public var attribute: String
        public var `operator`: String
    }

    public struct Effects: Codable, Sendable, Equatable {
        /// Neon glow on keywords and strings (Synthwave '84). Off unless the user enables it.
        public var glow: Bool
        public init(glow: Bool = false) { self.glow = glow }
    }

    public var id: String
    public var name: String
    public var appearance: Appearance
    /// Attribution for ported themes, shown in the picker.
    public var credit: String?
    public var ui: UI
    public var syntax: Syntax
    public var lanes: [String]
    public var effects: Effects?

    /// Syntax colour for a token kind name (matches `EditorCore.TokenKind.rawValue`).
    public func syntaxColor(_ kind: String) -> String? {
        switch kind {
        case "keyword": syntax.keyword
        case "string": syntax.string
        case "comment": syntax.comment
        case "number": syntax.number
        case "constant": syntax.constant
        case "type": syntax.type
        case "function": syntax.function
        case "property": syntax.property
        case "attribute": syntax.attribute
        case "operator": syntax.operator
        default: nil
        }
    }
}

/// An sRGB colour parsed from a hex string, with WCAG helpers.
public struct RGBA: Sendable, Equatable {
    public var r, g, b, a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }

    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            r = Double((v >> 16) & 0xFF) / 255; g = Double((v >> 8) & 0xFF) / 255; b = Double(v & 0xFF) / 255; a = 1
        } else {
            r = Double((v >> 24) & 0xFF) / 255; g = Double((v >> 16) & 0xFF) / 255
            b = Double((v >> 8) & 0xFF) / 255; a = Double(v & 0xFF) / 255
        }
    }

    /// Composites this colour over an opaque background.
    public func over(_ bg: RGBA) -> RGBA {
        RGBA(r: r * a + bg.r * (1 - a), g: g * a + bg.g * (1 - a), b: b * a + bg.b * (1 - a), a: 1)
    }

    /// WCAG 2.x relative luminance.
    public var relativeLuminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// WCAG contrast ratio (1...21) between two opaque colours.
    public static func contrast(_ x: RGBA, _ y: RGBA) -> Double {
        let l1 = x.relativeLuminance, l2 = y.relativeLuminance
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}

public enum ThemeLibrary {
    /// All bundled themes, sorted light first then by name.
    public static let bundled: [Theme] = {
        guard let urls = Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: "Themes") else { return [] }
        let decoder = JSONDecoder()
        return urls.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(Theme.self, from: data)
        }.sorted { ($0.appearance.rawValue, $0.name) < ($1.appearance.rawValue, $1.name) }
    }()

    public static func theme(id: String) -> Theme? { bundled.first { $0.id == id } }

    public static let defaultLightID = "paper"
    public static let defaultDarkID = "dusk"
}
