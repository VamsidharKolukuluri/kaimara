import Foundation
import Testing
@testable import GitKit

@Suite struct StatusParserTests {
    @Test func parsesPorcelainV2() {
        let raw = [
            "# branch.oid 1234567890abcdef",
            "# branch.head main",
            "# branch.upstream origin/main",
            "# branch.ab +2 -1",
            "1 .M N... 100644 100644 100644 aaa bbb src/a file.txt",
            "1 A. N... 000000 100644 100644 000 ccc new.txt",
            "2 R. N... 100644 100644 100644 ddd eee R100 renamed.txt",
            "old name.txt",
            "u UU N... 100644 100644 100644 100644 a b c conflict.txt",
            "? untracked dir/x.txt",
            "",
        ].joined(separator: "\0")
        let s = StatusParser.parse(Data(raw.utf8))
        #expect(s.branch.head == "main")
        #expect(s.branch.oid == "1234567890abcdef")
        #expect(s.branch.upstream == "origin/main")
        #expect(s.branch.ahead == 2 && s.branch.behind == 1)
        #expect(s.entries.count == 5)
        #expect(s.entries[0].path == "src/a file.txt")
        #expect(s.entries[0].hasUnstagedChanges && !s.entries[0].isStaged)
        #expect(s.entries[1].isStaged && s.entries[1].badge == "A")
        #expect(s.entries[2].kind == .renamed && s.entries[2].originalPath == "old name.txt")
        #expect(s.entries[3].kind == .unmerged && s.entries[3].badge == "U")
        #expect(s.entries[4].kind == .untracked && s.entries[4].path == "untracked dir/x.txt")
    }

    @Test func initialAndDetached() {
        let s = StatusParser.parse(Data("# branch.oid (initial)\0# branch.head (detached)\0".utf8))
        #expect(s.branch.oid == nil && s.branch.head == nil)
    }
}

@Suite struct DiffParserTests {
    static let sample = """
    diff --git a/f.txt b/f.txt
    index 111..222 100644
    --- a/f.txt
    +++ b/f.txt
    @@ -1,3 +1,3 @@ func x()
     a
    -b
    +B
     c
    @@ -10 +10,2 @@
     j
    +k
    \\ No newline at end of file
    diff --git a/new.txt b/new.txt
    new file mode 100644
    index 0000000..333
    --- /dev/null
    +++ b/new.txt
    @@ -0,0 +1 @@
    +hello
    diff --git a/img.png b/img.png
    index 1..2 100644
    Binary files a/img.png and b/img.png differ

    """

    @Test func parsesFilesAndHunks() throws {
        let files = DiffParser.parse(Self.sample)
        #expect(files.count == 3)
        let f = files[0]
        #expect(f.path == "f.txt" && !f.isNewFile)
        #expect(f.hunks.count == 2)
        let h = f.hunks[0]
        #expect(h.oldStart == 1 && h.oldCount == 3 && h.newStart == 1 && h.newCount == 3)
        #expect(h.section == "func x()")
        #expect(h.lines.map(\.kind) == [.context, .removed, .added, .context])
        #expect(h.lines[2].newLine == 2 && h.lines[1].oldLine == 2)
        #expect(f.hunks[1].oldCount == 1 && f.hunks[1].newCount == 2)
        #expect(f.hunks[1].lines.last?.kind == .noNewline)
        #expect(files[1].isNewFile && files[1].path == "new.txt")
        #expect(files[2].isBinary && files[2].hunks.isEmpty)
    }

    @Test func removedLineThatLooksLikeHeader() {
        let text = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1 @@\n--- not a header\n keep\n"
        let f = DiffParser.parse(text)[0]
        #expect(f.hunks[0].lines.map(\.kind) == [.removed, .context])
        #expect(f.hunks[0].lines[0].text == "-- not a header")
    }

    @Test func hunkIdIsPositionIndependent() {
        let a = Hunk(oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, section: "", lines: [DiffLine(kind: .added, text: "x", oldLine: nil, newLine: 1)])
        let b = Hunk(oldStart: 9, oldCount: 1, newStart: 12, newCount: 1, section: "", lines: [DiffLine(kind: .added, text: "x", oldLine: nil, newLine: 12)])
        #expect(a.id == b.id)
    }

    @Test func roundTripPatchText() {
        let f = DiffParser.parse(Self.sample)[0]
        let again = DiffParser.parse(f.patchText)[0]
        #expect(again.hunks == f.hunks)
    }
}
