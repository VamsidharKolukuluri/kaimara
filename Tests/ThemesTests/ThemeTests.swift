import Foundation
import Testing
@testable import Themes

@Suite struct ThemeTests {
    @Test func bundledThemesLoad() {
        let ids = Set(ThemeLibrary.bundled.map(\.id))
        #expect(ids.contains("paper"))
        #expect(ids.contains("dusk"))
        // Every JSON file in the bundle decodes (a broken file would be silently dropped).
        let files = Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: "Themes") ?? []
        #expect(files.count == ThemeLibrary.bundled.count)
        #expect(ids.count == ThemeLibrary.bundled.count, "theme ids are unique")
    }

    @Test func everyColourParses() throws {
        for t in ThemeLibrary.bundled {
            let mirror = Mirror(reflecting: t.ui).children.map { $0.value as! String }
                + Mirror(reflecting: t.syntax).children.map { $0.value as! String } + t.lanes
            for hex in mirror { #expect(RGBA(hex: hex) != nil, "\(t.id): \(hex)") }
            #expect(t.lanes.count >= 4, "\(t.id) needs at least 4 lane colours")
        }
    }

    /// WCAG AA: body text 4.5:1. Syntax colours must be at least 3:1 (AA for
    /// large text); comments are deliberately dimmed but stay readable.
    @Test func contrastMeetsWCAG() throws {
        for t in ThemeLibrary.bundled {
            let bg = try #require(RGBA(hex: t.ui.background))
            let text = try #require(RGBA(hex: t.ui.text)).over(bg)
            #expect(RGBA.contrast(text, bg) >= 4.5, "\(t.id) body text \(RGBA.contrast(text, bg))")
            for (name, value) in Mirror(reflecting: t.syntax).children.map({ ($0.label!, $0.value as! String) }) {
                let c = try #require(RGBA(hex: value)).over(bg)
                #expect(RGBA.contrast(c, bg) >= 3.0, "\(t.id).\(name) \(RGBA.contrast(c, bg))")
            }
            let secondary = try #require(RGBA(hex: t.ui.secondaryText)).over(bg)
            #expect(RGBA.contrast(secondary, bg) >= 3.0, "\(t.id) secondary text")
        }
    }

    @Test func contrastMath() {
        let white = RGBA(r: 1, g: 1, b: 1), black = RGBA(r: 0, g: 0, b: 0)
        #expect(abs(RGBA.contrast(white, black) - 21) < 0.01)
        #expect(RGBA(hex: "#FF000080")!.a > 0.5 && RGBA(hex: "#FF000080")!.a < 0.51)
        #expect(RGBA(hex: "nope") == nil)
    }
}
