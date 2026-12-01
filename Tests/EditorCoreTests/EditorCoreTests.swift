import Foundation
import Testing
@testable import EditorCore

@Suite struct LineIndexTests {
    @Test func linesAndOffsets() {
        let idx = LineIndex("ab\ncd\r\nef")
        #expect(idx.lineCount == 3)
        #expect(idx.lineStarts == [0, 3, 7])
        #expect(idx.lineNumber(at: 0) == 1)
        #expect(idx.lineNumber(at: 3) == 2)
        #expect(idx.lineNumber(at: 6) == 2)
        #expect(idx.lineNumber(at: 8) == 3)
        #expect(idx.lineNumber(at: 999) == 3)
        #expect(idx.range(ofLine: 2) == NSRange(location: 3, length: 4))
        #expect(idx.range(ofLine: 3) == NSRange(location: 7, length: 2))
        #expect(idx.range(ofLine: 4) == nil)
        #expect(idx.column(at: 8) == 2)
    }

    @Test func emptyAndTrailingNewline() {
        #expect(LineIndex("").lineCount == 1)
        let idx = LineIndex("a\n")
        #expect(idx.lineCount == 2)
        #expect(idx.range(ofLine: 2) == NSRange(location: 2, length: 0))
    }

    @Test func utf16Offsets() {
        // The emoji is two UTF-16 code units; offsets must match NSString.
        let idx = LineIndex("😀x\ny")
        #expect(idx.lineStarts == [0, 4])
    }

    @Test func lineEndings() {
        #expect(LineEnding.detect("a\nb\n") == .lf)
        #expect(LineEnding.detect("a\r\nb\r\n") == .crlf)
        #expect(LineEnding.detect("a\rb\r") == .cr)
        #expect(LineEnding.detect("") == .lf)
    }

    @Test func search() {
        #expect(TextSearch.ranges(of: "ab", in: "abcabAB") == [NSRange(location: 0, length: 2), NSRange(location: 3, length: 2)])
        #expect(TextSearch.ranges(of: "ab", in: "abcabAB", caseSensitive: false).count == 3)
        #expect(TextSearch.ranges(of: "", in: "abc").isEmpty)
        #expect(TextSearch.ranges(of: "aa", in: "aaaa").count == 2)
        #expect(TextSearch.looksBinary(Data([0x41, 0x00])))
        #expect(!TextSearch.looksBinary(Data("hello".utf8)))
    }

    @Test func indentation() {
        #expect(leadingIndentation(ofLineAt: 8, in: "x\n    \tfoo") == "    \t")
    }

    @Test func languageDetection() {
        #expect(SourceLanguage.detect(fileName: "a/b/main.swift") == .swift)
        #expect(SourceLanguage.detect(fileName: "x.TSX") == .tsx)
        #expect(SourceLanguage.detect(fileName: "Makefile") == .plainText)
        #expect(SourceLanguage.detect(fileName: "lib.rs") == .rust)
        #expect(SourceLanguage.detect(fileName: "Package.resolved") == .json)
        #expect(SourceLanguage.detect(fileName: "flake.lock") == .json)
        #expect(SourceLanguage.detect(fileName: "Cargo.lock") == .plainText)
        #expect(SourceLanguage.sniff("{\n  \"a\": 1\n}\n") == .json)
        #expect(SourceLanguage.sniff("[1, 2]") == .json)
        #expect(SourceLanguage.sniff("#!/usr/bin/env python3\nprint(1)\n") == .python)
        #expect(SourceLanguage.sniff("#!/usr/bin/env node\n") == .javascript)
        #expect(SourceLanguage.sniff("[section]\nkey = 1\n") == .plainText)
        #expect(SourceLanguage.sniff("hello {") == .plainText)
    }
}

@Suite struct HighlighterTests {
    let h = SyntaxHighlighter()

    @Test(arguments: SourceLanguage.allCases.filter { $0 != .plainText && $0 != .latex })
    func queriesCompile(_ lang: SourceLanguage) {
        #expect(h.queryCompiles(lang), "highlight query for \(lang) does not compile")
    }

    @Test func cppJavaRubyAndShellAreDetectedAndColoured() {
        #expect(SourceLanguage.detect(fileName: "a.cpp") == .cpp && SourceLanguage.detect(fileName: "a.hpp") == .cpp)
        #expect(SourceLanguage.detect(fileName: "Main.java") == .java && SourceLanguage.detect(fileName: "a.rb") == .ruby)
        #expect(SourceLanguage.detect(fileName: "run.sh") == .shell && SourceLanguage.sniff("#!/bin/bash\necho hi\n") == .shell)
        #expect(kind("class Box { public: int size() const; };", "class", .cpp) == .keyword)
        #expect(kind("std::vector<int> v; // note", "// note", .cpp) == .comment)
        #expect(kind("public class Main { String s = \"hi\"; }", "\"hi\"", .java) == .string)
        #expect(kind("def area(w)\n  w * 2\nend\n", "def", .ruby) == .keyword)
        #expect(SourceLanguage.detect(fileName: "primes.lua") == .lua)
        #expect(kind("local function area(w)\n  return w * 2 -- twice\nend\n", "local", .lua) == .keyword)
        #expect(kind("local function area(w)\n  return w * 2 -- twice\nend\n", "-- twice", .lua) == .comment)
        #expect(kind("print(\"hi\")\n", "\"hi\"", .lua) == .string)
        #expect(kind("if [ -f x ]; then echo \"yes\"; fi\n", "\"yes\"", .shell) == .string)
    }

    func kind(_ text: String, _ needle: String, _ lang: SourceLanguage) -> TokenKind? {
        let tokens = h.highlight(text, language: lang)
        let r = (text as NSString).range(of: needle)
        return SyntaxHighlighter.kind(at: r.location, in: tokens)
    }

    @Test func swift() {
        let src = "// note\nlet x = \"hi\" + 42\nfunc foo() {}\n"
        #expect(kind(src, "// note", .swift) == .comment)
        #expect(kind(src, "let", .swift) == .keyword)
        #expect(kind(src, "\"hi\"", .swift) == .string)
        #expect(kind(src, "42", .swift) == .number)
        #expect(kind(src, "func", .swift) == .keyword)
    }

    @Test func python() {
        let src = "def f(a):\n    return 'x'  # c\n"
        #expect(kind(src, "def", .python) == .keyword)
        #expect(kind(src, "'x'", .python) == .string)
        #expect(kind(src, "# c", .python) == .comment)
        #expect(kind(src, "f(", .python) == .function)
    }

    @Test func javascriptAndTypeScript() {
        let js = "const a = 1; // hi\n"
        #expect(kind(js, "const", .javascript) == .keyword)
        #expect(kind(js, "// hi", .javascript) == .comment)
        let ts = "interface P { name: string }\n"
        #expect(kind(ts, "interface", .typescript) == .keyword)
        #expect(kind(ts, "string", .typescript) == .type)
    }

    @Test func jsonGoRustC() {
        #expect(kind("{\"k\": 12}", "12", .json) == .number)
        #expect(kind("package main\nfunc main() {}\n", "func", .go) == .keyword)
        #expect(kind("fn main() { let s = \"x\"; }", "\"x\"", .rust) == .string)
        #expect(kind("int main(void) { return 0; }", "return", .c) == .keyword)
    }

    @Test func plainTextAndBrokenInput() {
        #expect(h.highlight("let x = ", language: .plainText).isEmpty)
        // Unbalanced input still parses (tree-sitter is error tolerant) and
        // every token stays inside the document.
        let src = "func (((( \"unterminated"
        let tokens = h.highlight(src, language: .swift)
        #expect(tokens.allSatisfy { NSMaxRange($0.range) <= (src as NSString).length })
    }

    @Test func captureMapping() {
        #expect(TokenKind.from(captureName: "keyword.function") == .keyword)
        #expect(TokenKind.from(captureName: "variable.builtin") == .keyword)
        #expect(TokenKind.from(captureName: "variable") == nil)
        #expect(TokenKind.from(captureName: "punctuation.bracket") == nil)
        #expect(TokenKind.from(captureName: "function.method") == .function)
    }
}

@Suite struct IncrementalHighlighterTests {
    func full(_ text: String, _ lang: SourceLanguage) -> [HighlightToken] {
        SyntaxHighlighter.shared.highlight(text, language: lang)
    }

    @Test func incrementalEditsMatchFullParse() {
        var text = "func a() {\n    let x = 1\n}\n"
        let h = IncrementalHighlighter(language: .swift)
        h.reset(text: text)
        let all = NSRange(location: 0, length: (text as NSString).length)
        #expect(h.tokens(in: all) == full(text, .swift))

        // Insert a string literal, then delete a keyword, then type a comment.
        let edits: [(NSRange, String)] = [
            (NSRange(location: 25, length: 0), "\n    let s = \"hi\""),
            (NSRange(location: 15, length: 3), "var"),
            (NSRange(location: 0, length: 0), "// top\n"),
        ]
        for (range, replacement) in edits {
            text = (text as NSString).replacingCharacters(in: range, with: replacement)
            h.edit(replacing: range, with: (replacement as NSString).length, newText: text)
            let r = NSRange(location: 0, length: (text as NSString).length)
            #expect(h.tokens(in: r) == full(text, .swift), "after inserting \(replacement)")
        }
    }

    /// Random edits with real row/column points still match a full parse.
    @Test func randomEditsWithPointsMatchFullParse() {
        var text = (0..<40).map { "let v\($0) = \"s\($0)\" // c\($0)" }.joined(separator: "\n")
        let h = IncrementalHighlighter(language: .swift)
        h.reset(text: text)
        var lines = LineIndex(text)
        let pieces = ["x", "\n", "\"", "//", " func f() {}\n", "é", ""]
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<60 {
            let ns = text as NSString
            let loc = Int.random(in: 0...ns.length, using: &rng)
            let len = Int.random(in: 0...min(6, ns.length - loc), using: &rng)
            let ins = pieces.randomElement(using: &rng)!
            let range = NSRange(location: loc, length: len)
            text = ns.replacingCharacters(in: range, with: ins)
            let before = lines
            lines.apply(replacing: range, insertedLength: (ins as NSString).length, in: text as NSString)
            h.edit(replacing: range, with: (ins as NSString).length, newText: text, oldLines: before, newLines: lines)
            let all = NSRange(location: 0, length: (text as NSString).length)
            #expect(h.tokens(in: all) == full(text, .swift))
        }
    }

    @Test func deferredEditsCatchUp() {
        var text = "let a = 1\nlet b = 2\n"
        let h = IncrementalHighlighter(language: .swift)
        h.reset(text: text)
        for (loc, ins) in [(0, "// "), (13, "\"x\" + "), (0, "\n")] {
            let range = NSRange(location: loc, length: 0)
            text = (text as NSString).replacingCharacters(in: range, with: ins)
            h.edit(replacing: range, with: (ins as NSString).length, newText: text, deferParse: true)
            #expect(h.needsParse)
        }
        h.reparseIfNeeded()
        #expect(!h.needsParse)
        #expect(h.tokens(in: NSRange(location: 0, length: (text as NSString).length)) == full(text, .swift))
    }

    @Test func rangeLimitedQuery() {
        let lines = (0..<400).map { "let v\($0) = \"s\($0)\"" }.joined(separator: "\n")
        let h = IncrementalHighlighter(language: .swift)
        h.reset(text: lines)
        let ns = lines as NSString
        let window = NSRange(location: ns.length / 2, length: 200)
        let tokens = h.tokens(in: window)
        #expect(!tokens.isEmpty)
        #expect(tokens.count < full(lines, .swift).count / 10, "only the window is queried")
        #expect(tokens.allSatisfy { NSIntersectionRange($0.range, NSRange(location: window.location - 100, length: 400)).length > 0 })
    }

    @Test func plainTextIsDisabled() {
        let h = IncrementalHighlighter(language: .plainText)
        h.reset(text: "hello")
        #expect(!h.isEnabled && h.tokens(in: NSRange(location: 0, length: 5)).isEmpty)
    }
}

@Suite struct IncrementalLineIndexTests {
    /// Random edits (including CR/LF splits) must give the same index as a full rescan.
    @Test func matchesFullRebuild() {
        var rng = SystemRandomNumberGenerator()
        let alphabet: [String] = ["a", "b", "\n", "\r", "\r\n", "xy", "\n\n", "é", "🙂"]
        for _ in 0..<300 {
            let text = NSMutableString(string: (0..<Int.random(in: 0..<30, using: &rng)).map { _ in alphabet.randomElement()! }.joined())
            var index = LineIndex(ns: text)
            for _ in 0..<20 {
                let loc = Int.random(in: 0...text.length, using: &rng)
                let len = Int.random(in: 0...(text.length - loc), using: &rng)
                let ins = (0..<Int.random(in: 0..<4, using: &rng)).map { _ in alphabet.randomElement()! }.joined()
                text.replaceCharacters(in: NSRange(location: loc, length: len), with: ins)
                index.apply(replacing: NSRange(location: loc, length: len), insertedLength: (ins as NSString).length, in: text)
                #expect(index == LineIndex(ns: text), "after edit at \(loc) len \(len) ins \(ins.debugDescription) -> \(String(text).debugDescription)")
            }
        }
    }
}
