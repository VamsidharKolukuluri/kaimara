import Foundation
import Testing
@testable import Agent

@Suite("ProjectSearch")
struct ProjectSearchTests {
    @Test func literalFindsEveryMatchOnALine() throws {
        let s = try ProjectSearch(.init(query: "a.b"))
        let hits = s.hits(in: "x a.b a.b\naxb\n", path: "f")
        #expect(hits.count == 1)
        #expect(hits[0].line == 1)
        #expect(hits[0].matches == [NSRange(location: 2, length: 3), NSRange(location: 6, length: 3)])
    }

    @Test func caseAndWholeWord() throws {
        #expect(try ProjectSearch(.init(query: "Foo")).matches(in: "foo FOO").count == 2)
        #expect(try ProjectSearch(.init(query: "Foo", caseSensitive: true)).matches(in: "foo FOO Foo").count == 1)
        let w = try ProjectSearch(.init(query: "id", wholeWord: true))
        #expect(w.matches(in: "id idle _id id2 (id)").count == 2)
    }

    @Test func regexAndBadRegex() throws {
        #expect(try ProjectSearch(.init(query: "pri+nt\\(", regex: true)).matches(in: "print(1)").count == 1)
        #expect(throws: WorkspaceError.self) { try ProjectSearch(.init(query: "((", regex: true)) }
    }

    @Test func replaceLiteralAndGroups() throws {
        let lit = try ProjectSearch(.init(query: "$x"))
        #expect(lit.replacing(in: "a $x b $x", with: "\\1$y") == ("a \\1$y b \\1$y", 2))
        let re = try ProjectSearch(.init(query: "(\\w+)@(\\w+)", regex: true))
        #expect(re.replacing(in: "me@home", with: "$2/$1").text == "home/me")
        #expect(re.replacement(for: NSRange(location: 0, length: 7), in: "me@home", with: "$2") == "home")
    }

    @Test func globs() throws {
        let s = try ProjectSearch(.init(query: "x", include: "src/**, *.md", exclude: "*.min.js, vendor"))
        #expect(s.accepts("src/a/b.swift"))
        #expect(s.accepts("docs/readme.md"))
        #expect(!s.accepts("lib/a.swift"))
        #expect(!s.accepts("src/app.min.js"))
        #expect(!s.accepts("src/vendor/x.swift"))
        let t = try ProjectSearch(.init(query: "x", include: "src/**/*.{ts,tsx}"))
        #expect(t.accepts("src/a.ts") && t.accepts("src/x/y/b.tsx"))
        #expect(!t.accepts("src/a.js") && !t.accepts("a.ts"))
    }

    @Test func runUsesUnsavedTextAndSkipsIgnored() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("build"), withIntermediateDirectories: true)
        try "needle\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "hay\n".write(to: dir.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "needle\n".write(to: dir.appendingPathComponent("build/c.txt"), atomically: true, encoding: .utf8)
        try "build/\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try ProjectSearch(.init(query: "needle"))
        let hits = try s.run(in: Workspace(root: dir), overrides: ["b.txt": "hay\nneedle"])
        #expect(Set(hits.map(\.path)) == ["a.txt", "b.txt"])
        #expect(hits.first { $0.path == "b.txt" }?.line == 2)
    }

    @Test func editsByLineAndMatch() throws {
        let s = try ProjectSearch(.init(query: "(o+)", regex: true))
        let text = "foo bo\nzoo"
        let all = s.edits(in: text, with: "[$1]")
        #expect(ProjectSearch.apply(all, to: text) == "f[oo] b[o]\nz[oo]")
        #expect(ProjectSearch.apply(s.edits(in: text, with: "0", line: 2), to: text) == "foo bo\nz0")
        #expect(ProjectSearch.apply(s.edits(in: text, with: "0", line: 1, match: 1), to: text) == "foo b0\nzoo")
    }

    @Test func rangesInFileCoordinates() throws {
        let s = try ProjectSearch(.init(query: "^a", regex: true))
        #expect(s.ranges(in: "ab\nba\nax") == [NSRange(location: 0, length: 1), NSRange(location: 6, length: 1)])
        #expect(try ProjectSearch(.init(query: "é")).ranges(in: "éé\né") == [NSRange(location: 0, length: 1), NSRange(location: 1, length: 1), NSRange(location: 3, length: 1)])
        #expect(try ProjectSearch(.init(query: "x")).ranges(in: "xxxx", limit: 2).count == 2)
    }
}

@Suite("Accounts")
struct AccountsTests {
    @Test func claudeStatus() {
        let signedIn = #"{"loggedIn": true, "authMethod": "claude.ai", "email": "a@b.c", "subscriptionType": "max"}"#
        #expect(AccountStatus.parseClaude(Data(signedIn.utf8)) == .init(state: .signedIn, email: "a@b.c", plan: "Max"))
        #expect(AccountStatus.parseClaude(Data(#"{"loggedIn": false, "authMethod": "none"}"#.utf8)).state == .signedOut)
        #expect(AccountStatus.parseClaude(Data("nope".utf8)).state == .unknown)
        #expect(AccountStatus(state: .signedIn, email: "a@b.c", plan: "Max").summary == "a@b.c · Max")
    }

    @Test func codexStatus() {
        #expect(AccountStatus.parseCodex(status: 0, output: "Logged in using ChatGPT\n").plan == "ChatGPT")
        #expect(AccountStatus.parseCodex(status: 1, output: "Not logged in\n").state == .signedOut)
    }

    @Test func urlInOutput() {
        let t = "Opening browser… If it doesn't open, visit: https://claude.ai/oauth/authorize?code=true&x=1 then paste the code"
        #expect(firstURL(in: t)?.host == "claude.ai")
        #expect(firstURL(in: "no link here") == nil)
    }
}
