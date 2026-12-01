import Foundation
import Testing
@testable import Typeset

@Suite struct TeXTests {
    @Test func parsesTectonicAndTeXErrors() {
        let log = """
        note: Running TeX ...
        error: doc.tex:5: Undefined control sequence
        error: halted on potentially-recoverable error as specified
        ! Missing $ inserted.
        <inserted text>
        l.12 x^2
        ! Undefined control sequence.
        l.5 \\foo
        error: doc.tex:5: Undefined control sequence
        """
        let issues = TeX.parseIssues(log)
        #expect(issues == [
            .init(line: 5, message: "Undefined control sequence"),
            .init(line: 12, message: "Missing $ inserted."),
            .init(line: 5, message: "Undefined control sequence."),
        ])
    }

    @Test func buildDirectoryIsStableAndOutsideTheSource() {
        let a = TeX.buildDirectory(for: URL(fileURLWithPath: "/x/paper.tex"))
        #expect(a == TeX.buildDirectory(for: URL(fileURLWithPath: "/x/paper.tex")))
        #expect(a != TeX.buildDirectory(for: URL(fileURLWithPath: "/y/paper.tex")))
        #expect(a.path.contains("/Caches/Kaimara/latex/"))
    }

    /// Needs an engine; skipped when none is installed.
    @Test(.enabled(if: TeX.findEngine() != nil)) func compilesWithInputsFromTheSourceFolder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-tex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "Included text.\n".write(to: dir.appendingPathComponent("part.tex"), atomically: true, encoding: .utf8)
        let src = dir.appendingPathComponent("doc.tex")
        let ok = try await TeX.compile("\\documentclass{article}\\begin{document}Hello \\input{part}\\end{document}\n",
                                       source: src, engine: TeX.findEngine()!)
        #expect(ok.succeeded, "\(ok.log)")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("doc.pdf").path), "nothing written next to the source")
        let bad = try await TeX.compile("\\documentclass{article}\\begin{document}\n\\foo\n\\end{document}\n", source: src, engine: TeX.findEngine()!)
        #expect(!bad.succeeded)
        #expect(bad.issues.contains { $0.line == 2 })
    }
}
