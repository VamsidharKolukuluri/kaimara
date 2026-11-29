import Foundation
import Testing
@testable import EditorCore

@Suite struct LaTeXTokensTests {
    func kinds(_ s: String) -> [(String, TokenKind)] {
        let ns = s as NSString
        return LaTeXTokens.tokens(in: ns, range: NSRange(location: 0, length: ns.length)).map { (ns.substring(with: $0.range), $0.kind) }
    }

    @Test func commandsEnvironmentsMathAndComments() {
        let k = kinds("\\begin{itemize} \\item $x^2$ \\textbf{b} % note\n\\section{A} 12pt \\(y\\)\n")
        #expect(k.map(\.0) == ["\\begin", "itemize", "\\item", "$x^2$", "\\textbf", "% note", "\\section", "12pt", "\\(y\\)"])
        #expect(k.map(\.1) == [.keyword, .type, .keyword, .string, .function, .comment, .keyword, .number, .string])
        #expect(SourceLanguage.detect(fileName: "paper.tex") == .latex)
        #expect(SourceLanguage.latex.displayName == "LaTeX")
    }

    @Test func escapedPercentAndDollarAreNotComments() {
        #expect(kinds("50\\% off \\$5\n").map(\.0) == ["50", "\\%", "\\$", "5"])
    }
}
