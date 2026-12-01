import Foundation
import Testing
@testable import EditorCore

@Suite struct EditingTests {
    /// Applies a change to `text`, marking the resulting selection with ‹ ›.
    private func apply(_ change: TextChange?, to text: String) -> String? {
        guard let change else { return nil }
        let m = NSMutableString(string: text)
        m.replaceCharacters(in: change.range, with: change.text)
        m.insert("›", at: NSMaxRange(change.selection))
        m.insert("‹", at: change.selection.location)
        return m as String
    }

    /// `text` with ‹ › around the selection (or one | for a caret) -> the text and the range.
    private func parse(_ marked: String) -> (NSString, NSRange) {
        if let bar = marked.range(of: "|") {
            let loc = (marked[..<bar.lowerBound] as Substring).utf16.count
            return (marked.replacingOccurrences(of: "|", with: "") as NSString, NSRange(location: loc, length: 0))
        }
        let a = (marked as NSString).range(of: "‹").location
        let plain = marked.replacingOccurrences(of: "‹", with: "")
        let b = (plain as NSString).range(of: "›").location
        return (plain.replacingOccurrences(of: "›", with: "") as NSString, NSRange(location: a, length: b - a))
    }

    @Test func commentTogglesOnOneLineKeepingTheCaretInItsWord() {
        let (t, s) = parse("    let x| = 1\n")
        let on = apply(Editing.toggleComment(t, selection: s, token: "//"), to: t as String)
        #expect(on == "    // let x‹› = 1\n")
        let (t2, s2) = parse("    // let x| = 1\n")
        #expect(apply(Editing.toggleComment(t2, selection: s2, token: "//"), to: t2 as String) == "    let x‹› = 1\n")
    }

    @Test func aBlockIsCommentedAtItsCommonIndentAndBlankLinesAreLeft() {
        let (t, s) = parse("def f():\n‹    a = 1\n\n        b = 2\n›c = 3\n")
        #expect(apply(Editing.toggleComment(t, selection: s, token: "#"), to: t as String)
                == "def f():\n‹    # a = 1\n\n    #     b = 2\n›c = 3\n")
    }

    @Test func aPartlyCommentedBlockGetsCommentedNotUncommented() {
        let (t, s) = parse("‹// a\nb\n›")
        #expect(apply(Editing.toggleComment(t, selection: s, token: "//"), to: t as String) == "‹// // a\n// b\n›")
        let (t2, s2) = parse("‹//a\n  // b\n›")
        #expect(apply(Editing.toggleComment(t2, selection: s2, token: "//"), to: t2 as String) == "‹a\n  b\n›")
    }

    @Test func languagesHaveTheirOwnCommentMarker() {
        #expect(Editing.commentToken(for: .python) == "#" && Editing.commentToken(for: .cpp) == "//" && Editing.commentToken(for: .latex) == "%")
        #expect(Editing.commentToken(for: .json) == nil)
    }

    @Test func indentAndOutdentMoveTheSelectedLines() {
        let (t, s) = parse("a\n‹b\n\nc›\nd")
        #expect(apply(Editing.indent(t, selection: s, unit: "  "), to: t as String) == "a\n‹  b\n\n  c›\nd")
        let (t2, s2) = parse("    a\n  ‹b\n\tc›\n")
        #expect(apply(Editing.outdent(t2, selection: s2, unit: "    "), to: t2 as String) == "    a\n‹b\nc›\n")
        let (t3, s3) = parse("a|b\n")
        #expect(Editing.outdent(t3, selection: s3, unit: "    ") == nil)
    }

    @Test func theIndentStepFollowsTheFile() {
        #expect(Editing.indentUnit(of: "a:\n  b\n    c\n") == "  ")
        #expect(Editing.indentUnit(of: "a {\n    b\n}\n") == "    ")
        #expect(Editing.indentUnit(of: "a {\n\tb\n}\n") == "\t")
        #expect(Editing.indentUnit(of: "flat\n") == "    ")
    }

    @Test func linesMoveUpAndDownIncludingTheLastLine() {
        let (t, s) = parse("one\ntw|o\nthree")
        #expect(apply(Editing.moveLines(t, selection: s, up: true), to: t as String) == "tw‹›o\none\nthree")
        #expect(apply(Editing.moveLines(t, selection: s, up: false), to: t as String) == "one\nthree\ntw‹›o")
        let (t2, s2) = parse("one\ntwo\nthr|ee")
        #expect(apply(Editing.moveLines(t2, selection: s2, up: true), to: t2 as String) == "one\nthr‹›ee\ntwo")
        #expect(Editing.moveLines(t2, selection: s2, up: false) == nil)
        let (t3, s3) = parse("o|ne\ntwo")
        #expect(Editing.moveLines(t3, selection: s3, up: true) == nil)
    }

    @Test func duplicateRepeatsTheLinesBelow() {
        let (t, s) = parse("a\nb|c\nd\n")
        #expect(apply(Editing.duplicateLines(t, selection: s), to: t as String) == "a\nbc\nb‹›c\nd\n")
        let (t2, s2) = parse("a\nla|st")
        #expect(apply(Editing.duplicateLines(t2, selection: s2), to: t2 as String) == "a\nlast\nla‹›st")
    }

    @Test func returnKeepsTheIndentAndDeepensAfterAnOpener() {
        func nl(_ marked: String, _ lang: SourceLanguage) -> String {
            let (t, s) = parse(marked)
            let r = Editing.newline(t, at: s.location, unit: "    ", language: lang)
            let m = NSMutableString(string: t)
            m.insert(r.text, at: s.location)
            m.insert("|", at: s.location + r.caretOffset)
            return m as String
        }
        #expect(nl("    x = 1|", .python) == "    x = 1\n    |")
        #expect(nl("def f():|", .python) == "def f():\n    |")
        #expect(nl("if (x) {|}", .c) == "if (x) {\n    |\n}")
        #expect(nl("  call(|", .swift) == "  call(\n      |")
        #expect(nl("a: 1|", .swift) == "a: 1\n|")   // a colon opens a block only in Python
    }

    @Test func bracketsAndQuotesClosePairsAndTypeOverThem() {
        func act(_ marked: String, _ c: Character, _ lang: SourceLanguage = .swift) -> Editing.PairAction? {
            let (t, s) = parse(marked)
            return Editing.pair(typing: c, in: t, selection: s, language: lang)
        }
        #expect(act("foo|", "(") == .insert(text: "()", caretOffset: 1))
        #expect(act("foo(|)", ")") == .skip)
        #expect(act("foo|bar", "(") == nil)                       // not in front of text
        #expect(act("x = |", "\"") == .insert(text: "\"\"", caretOffset: 1))
        #expect(act("\"abc|\"", "\"") == .skip)
        #expect(act("don|", "'") == nil)                          // an apostrophe in a word
        #expect(act("fn f<|", "'", .rust) == nil)                 // a lifetime
        #expect(act("‹abc›", "[") == .wrap(open: "[", close: "]"))
        #expect(act("abc|", "(", .plainText) == nil)
    }

    @Test func backspaceInAnEmptyPairTakesBoth() {
        let (t, s) = parse("f(|)")
        #expect(Editing.emptyPair(in: t, at: s.location) == NSRange(location: 1, length: 2))
        let (t2, s2) = parse("f(a|)")
        #expect(Editing.emptyPair(in: t2, at: s2.location) == nil)
    }

    @Test func bracketsFindTheirPartners() {
        let t = "f(a[1], {b: (c)})" as NSString
        #expect(Editing.matchingBrackets(in: t, at: 2).map { [$0.0, $0.1] } == [1, 16])     // after "("
        #expect(Editing.matchingBrackets(in: t, at: 17).map { [$0.0, $0.1] } == [1, 16])    // after the last ")"
        #expect(Editing.matchingBrackets(in: t, at: 4).map { [$0.0, $0.1] } == [3, 5])      // before/after "["
        #expect(Editing.matchingBrackets(in: t, at: 9) == nil || Editing.matchingBrackets(in: t, at: 9)!.0 == 8)
        #expect(Editing.matchingBrackets(in: "(((" as NSString, at: 1) == nil)
        #expect(Editing.matchingBrackets(in: "abc" as NSString, at: 1) == nil)
    }
}
