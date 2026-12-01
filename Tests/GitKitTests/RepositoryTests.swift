import Foundation
import Testing
@testable import GitKit

@Suite struct RepositoryTests {
    @Test func statusReflectsWorktreeAndIndex() throws {
        let r = try TempRepo()
        try r.write("src/app.txt", "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n")
        try r.write("notes/new file.md", "hello\n")
        let s = try r.git.status()
        #expect(s.branch.head == "main")
        #expect(s.unstaged.map(\.path).sorted() == ["notes/new file.md", "src/app.txt"])
        #expect(s.staged.isEmpty)
        try r.git.stage(paths: ["notes/new file.md"])
        let s2 = try r.git.status()
        #expect(s2.staged.map(\.path) == ["notes/new file.md"])
        try r.git.unstage(paths: ["notes/new file.md"])
        #expect(try r.git.status().staged.isEmpty)
    }

    @Test func discoverRoot() throws {
        let r = try TempRepo()
        let sub = r.url.appendingPathComponent("src")
        #expect(Git.discoverRoot(from: sub)?.resolvingSymlinksInPath().path == r.url.path)
        let notRepo = FileManager.default.temporaryDirectory.appendingPathComponent("kaimara-norepo-\(UUID())")
        try FileManager.default.createDirectory(at: notRepo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: notRepo) }
        #expect(Git.discoverRoot(from: notRepo) == nil)
    }

    @Test func unstagedAndStagedDiffs() throws {
        let r = try TempRepo()
        try r.write("src/app.txt", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n")
        let d = try #require(try r.git.diff(path: "src/app.txt", staged: false))
        #expect(d.hunks.count == 1)
        #expect(d.hunks[0].lines.contains { $0.kind == .added && $0.text == "TEN" })
        #expect(try r.git.diff(path: "src/app.txt", staged: true) == nil)
        try r.write("u.txt", "a\nb\n")
        let u = try #require(try r.git.diff(path: "u.txt", staged: false, untracked: true))
        #expect(u.isNewFile && u.hunks[0].addedCount == 2)
    }

    @Test func stageAndUnstageSingleHunk() throws {
        let r = try TempRepo()
        // Two edits far apart produce two hunks.
        try r.write("src/app.txt", "ONE\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n")
        let d = try #require(try r.git.diff(path: "src/app.txt", staged: false))
        #expect(d.hunks.count == 2)
        try r.git.stage(hunk: d.hunks[1], of: d)

        let staged = try #require(try r.git.diff(path: "src/app.txt", staged: true))
        #expect(staged.hunks.count == 1)
        #expect(staged.hunks[0].lines.contains { $0.text == "TEN" && $0.kind == .added })
        let unstaged = try #require(try r.git.diff(path: "src/app.txt", staged: false))
        #expect(unstaged.hunks.count == 1)
        #expect(unstaged.hunks[0].lines.contains { $0.text == "ONE" && $0.kind == .added })
        // Worktree untouched by staging.
        #expect(r.read("src/app.txt")?.hasPrefix("ONE") == true)

        try r.git.unstage(hunk: staged.hunks[0], of: staged)
        #expect(try r.git.diff(path: "src/app.txt", staged: true) == nil)
        #expect(try r.git.diff(path: "src/app.txt", staged: false)?.hunks.count == 2)
    }

    @Test func discardHunk() throws {
        let r = try TempRepo()
        try r.write("src/app.txt", "ONE\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n")
        let d = try #require(try r.git.diff(path: "src/app.txt", staged: false))
        try r.git.discard(hunk: d.hunks[0], of: d)
        #expect(r.read("src/app.txt") == "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n")
    }

    @Test func commitAndLog() throws {
        let r = try TempRepo()
        try r.write("a.txt", "x\n")
        try r.git.stage(paths: ["a.txt"])
        let oid = try r.git.commit(message: "Add a\n\nBody line")
        let log = try r.git.log()
        #expect(log.count == 2)
        #expect(log[0].oid == oid && log[0].subject == "Add a" && log[0].author == "Test")
        #expect(try r.git.status().entries.isEmpty)
    }

    @Test func commitWithNothingStagedFails() throws {
        let r = try TempRepo()
        #expect(throws: GitError.self) { try r.git.commit(message: "empty") }
    }

    @Test func branches() throws {
        let r = try TempRepo()
        try r.git.createBranch("feature/x")
        #expect(r.git.currentBranch() == "feature/x")
        let names = try r.git.branches().map(\.name)
        #expect(names.contains("main") && names.contains("feature/x"))
        try r.git.switchBranch("main")
        #expect(try r.git.branches().first { $0.isCurrent }?.name == "main")
        try r.git.createBranch("other", checkout: false)
        #expect(r.git.currentBranch() == "main")
        #expect(throws: GitError.self) { try r.git.switchBranch("does-not-exist") }
    }

    @Test func unbornRepository() throws {
        let r = try TempRepo(commitInitial: false)
        #expect(try r.git.log().isEmpty)
        #expect(try r.git.branches().map(\.name) == ["main"])
        try r.write("f.txt", "x\n")
        try r.git.stage(paths: ["f.txt"])
        try r.git.unstage(paths: ["f.txt"])
        #expect(try r.git.status().entries.first?.kind == .untracked)
    }

    @Test func listFilesRespectsIgnore() throws {
        let r = try TempRepo()
        try r.write(".gitignore", "build/\n")
        try r.write("build/out.o", "bin")
        try r.write("new.txt", "n")
        let files = try r.git.listFiles()
        #expect(files.contains("new.txt") && files.contains("README.md"))
        #expect(!files.contains("build/out.o"))
    }
}

@Suite struct OptionalLockTests {
    /// `status` must not rewrite .git/index (an FSEvents feedback loop otherwise).
    @Test func statusDoesNotTouchIndex() throws {
        let r = try TempRepo()
        let index = r.url.appendingPathComponent(".git/index")
        // Make the cached stat info stale so a normal `git status` would refresh the index.
        try r.write("README.md", "# Demo\n")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)],
                                              ofItemAtPath: r.url.appendingPathComponent("README.md").path)
        let before = try Data(contentsOf: index)
        let date = try FileManager.default.attributesOfItem(atPath: index.path)[.modificationDate] as? Date
        _ = try r.git.status()
        #expect(try Data(contentsOf: index) == before)
        #expect(try FileManager.default.attributesOfItem(atPath: index.path)[.modificationDate] as? Date == date)
    }
}
