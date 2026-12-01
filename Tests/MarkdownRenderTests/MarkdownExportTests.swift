import AppKit
import PDFKit
import Testing
@testable import MarkdownRender

@Suite struct MarkdownExportTests {
    let source = "# Field notes\n\nSome *quiet* text.\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet x = 1\n```\n"

    @Test @MainActor func pdfHasPagesAndText() throws {
        let long = source + (1...120).map { "Paragraph \($0) with enough words to wrap across the line." }.joined(separator: "\n\n")
        let rendered = MarkdownRenderer(style: .plain).render(long)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-export-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try MarkdownExport.pdf(rendered, to: url, page: .a4)
        let pdf = try #require(PDFDocument(url: url))
        #expect(pdf.pageCount > 1)
        let first = try #require(pdf.page(at: 0))
        #expect(abs(first.bounds(for: .mediaBox).width - 595) < 1)
        #expect(pdf.string?.contains("Field notes") == true)
        #expect(pdf.string?.contains("Paragraph 120") == true)
    }

    @Test func htmlIsStandalone() {
        let html = MarkdownExport.html(source, title: "fallback")
        #expect(html.hasPrefix("<!doctype html>"))
        #expect(html.contains("<title>Field notes</title>"))
        #expect(html.contains("<h1>Field notes</h1>"))
        #expect(html.contains("<table>"))
        #expect(html.contains("<em>quiet</em>"))
        #expect(MarkdownExport.html("no heading", title: "a<b").contains("<title>a&lt;b</title>"))
    }
}
