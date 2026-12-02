import Foundation
import Testing
@testable import GitKit

@Suite struct CheckpointTests {
    @Test func createDoesNotTouchIndexHeadOrBranches() throws {
        let r = try TempRepo()
        try r.write("src/app.txt", "changed\n")
        try r.write("staged.txt", "staged\n")
        try r.git.stage(paths: ["staged.txt"])
        let indexBefore = r.indexBytes()
        let headBefore = r.git.headCommit()
        let statusBefore = try r.git.status()
        let refsBefore = try r.git.run(["for-each-ref", "refs/heads", "refs/tags"])

        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "turn 1")

        #expect(r.indexBytes() == indexBefore)
        #expect(r.git.headCommit() == headBefore)
        #expect(try r.git.status() == statusBefore)
        #expect(try r.git.run(["for-each-ref", "refs/heads", "refs/tags"]) == refsBefore)
        #expect(try r.git.run(["stash", "list"]).isEmpty)
        #expect(cp.number == 1 && cp.label == "turn 1" && cp.head == headBefore)
        #expect(cp.indexTree != nil)
        #expect(String(decoding: store.contents(of: "src/app.txt", in: cp) ?? Data(), as: UTF8.self) == "changed\n")
    }

    @Test func listingAndNumbering() throws {
        let r = try TempRepo()
        let store = CheckpointStore(git: r.git)
        try store.create(label: "a")
        try r.write("x.txt", "1")
        try store.create(label: "b\nwith newline")
        let all = try store.list()
        #expect(all.map(\.number) == [1, 2])
        #expect(all[1].label == "b with newline")
        // Chained: checkpoint 2's parent is checkpoint 1.
        #expect(try r.git.trimmed(["rev-parse", "\(all[1].oid)^"]) == all[0].oid)
        try store.deleteAll()
        #expect(try store.list().isEmpty)
    }

    @Test func checkpointsFromTheOldNameComeAcross() throws {
        let r = try TempRepo()
        let store = CheckpointStore(git: r.git)
        try store.create(label: "old one")
        try r.write("x.txt", "1")
        try store.create(label: "old two")
        // Put them where the app kept them when it was called Cairn.
        for c in try store.list() {
            _ = try r.git.run(["update-ref", "refs/cairn/checkpoints/\(c.number)", c.oid])
            _ = try r.git.run(["update-ref", "-d", c.ref])
        }
        // Number 1 is already taken under the new name (here by the commit of "old two").
        let two = try r.git.trimmed(["rev-parse", "refs/cairn/checkpoints/2"])
        _ = try r.git.run(["update-ref", "refs/kaimara/checkpoints/1", two])
        let all = try store.list()
        #expect(all.map(\.label) == ["old two", "old two"] && all.map(\.number) == [1, 2])
        // The next one made continues the numbering.
        try store.create(label: "new")
        #expect(try store.list().last?.number == 3)
        // The one whose number was taken is left in place, not lost.
        #expect(try r.git.trimmed(["for-each-ref", "--format=%(refname)", "refs/cairn/"]) == "refs/cairn/checkpoints/1")
    }

    @Test func rewindRestoresModifiedDeletedAndUntracked() throws {
        let r = try TempRepo()
        try r.write("untracked/keep.txt", "keep me\n")
        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "before agent")

        // The "agent" edits, deletes, creates and removes an untracked file.
        try r.write("src/app.txt", "rewritten\n")
        try r.remove("README.md")
        try r.write("brand/new/deep.txt", "new\n")
        try r.remove("untracked/keep.txt")

        let changes = try store.changesSince(cp)
        #expect(Set(changes.map(\.path)) == ["src/app.txt", "README.md", "brand/new/deep.txt", "untracked/keep.txt"])

        try store.rewind(to: cp)
        #expect(r.read("src/app.txt") == "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n")
        #expect(r.read("README.md") == "# Demo\n")
        #expect(r.read("untracked/keep.txt") == "keep me\n")
        #expect(!r.exists("brand/new/deep.txt"))
        #expect(!r.exists("brand"), "empty directories left by the agent are pruned")
        #expect(try store.changesSince(cp).isEmpty)
    }

    @Test func rewindIsUndoable() throws {
        let r = try TempRepo()
        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "clean")
        try r.write("src/app.txt", "agent edit\n")
        try r.write("agent.txt", "made by agent\n")
        let safety = try store.rewind(to: cp)
        #expect(!r.exists("agent.txt"))
        try store.rewind(to: safety)
        #expect(r.read("src/app.txt") == "agent edit\n")
        #expect(r.read("agent.txt") == "made by agent\n")
        #expect(try store.list().count == 3)
    }

    @Test func rewindKeepsDirtyIndexAndIgnoredFiles() throws {
        let r = try TempRepo()
        try r.write(".gitignore", "*.log\n")
        try r.write("debug.log", "ignored v1\n")
        // A dirty index: staged content differs from both HEAD and worktree.
        try r.write("src/app.txt", "staged version\n")
        try r.git.stage(paths: ["src/app.txt"])
        try r.write("src/app.txt", "worktree version\n")
        let indexBefore = r.indexBytes()
        let stagedDiffBefore = try r.git.diff(path: "src/app.txt", staged: true)

        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "dirty")
        try r.write("src/app.txt", "agent version\n")
        try r.write("debug.log", "ignored v2\n")
        try store.rewind(to: cp)

        #expect(r.read("src/app.txt") == "worktree version\n")
        #expect(r.read("debug.log") == "ignored v2\n", "ignored files are never touched")
        #expect(r.indexBytes() == indexBefore)
        #expect(try r.git.diff(path: "src/app.txt", staged: true) == stagedDiffBefore)
        // The index tree was recorded and differs from the worktree snapshot.
        #expect(cp.indexTree != nil && cp.indexTree != cp.tree)
    }

    @Test func rewindAcrossCommitsLeavesHeadAlone() throws {
        let r = try TempRepo()
        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "t0")
        try r.write("committed.txt", "c\n")
        try r.git.stage(paths: ["committed.txt"])
        let newHead = try r.git.commit(message: "user commit")
        try store.rewind(to: cp)
        #expect(r.git.headCommit() == newHead)
        #expect(!r.exists("committed.txt"))
        // From git's perspective the committed file is now deleted in the worktree.
        #expect(try r.git.status().entries.first { $0.path == "committed.txt" }?.worktreeCode == "D")
    }

    @Test func unbornRepoAndTypeChanges() throws {
        let r = try TempRepo(commitInitial: false)
        try r.write("a.txt", "first\n")
        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "unborn")
        #expect(cp.head == nil)
        // File becomes a directory.
        try r.remove("a.txt")
        try r.write("a.txt/inner.txt", "now a dir\n")
        try store.rewind(to: cp)
        #expect(r.read("a.txt") == "first\n")
    }

    @Test func diffSinceCheckpointAndHunkRevert() throws {
        let r = try TempRepo()
        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "t")
        try r.write("src/app.txt", "ONE\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nTEN\n")
        try r.write("fresh.txt", "brand new\n")
        let diffs = try store.diffSince(cp)
        #expect(Set(diffs.map(\.path)) == ["src/app.txt", "fresh.txt"])
        let app = try #require(diffs.first { $0.path == "src/app.txt" })
        #expect(app.hunks.count == 2)
        // Rejecting one hunk = reverse-applying it to the working tree.
        try r.git.discard(hunk: app.hunks[0], of: app)
        #expect(r.read("src/app.txt")?.hasPrefix("one\n") == true)
        #expect(r.read("src/app.txt")?.hasSuffix("TEN\n") == true)
        // Rejecting a new file's only hunk deletes the file.
        let fresh = try #require(try store.diffSince(cp, paths: ["fresh.txt"]).first)
        try r.git.discard(hunk: fresh.hunks[0], of: fresh)
        #expect(!r.exists("fresh.txt"))
    }

    @Test func pathsWithSpacesAndUnicode() throws {
        let r = try TempRepo()
        let store = CheckpointStore(git: r.git)
        try r.write("dir with space/naïve file.txt", "v1\n")
        let cp = try store.create(label: "u")
        try r.write("dir with space/naïve file.txt", "v2\n")
        try store.rewind(to: cp)
        #expect(r.read("dir with space/naïve file.txt") == "v1\n")
    }

    @Test func binaryFiles() throws {
        let r = try TempRepo()
        let bytes = Data([0, 1, 2, 255, 0, 7])
        try bytes.write(to: r.url.appendingPathComponent("blob.bin"))
        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "bin")
        try Data([9, 9]).write(to: r.url.appendingPathComponent("blob.bin"))
        try store.rewind(to: cp)
        #expect(try Data(contentsOf: r.url.appendingPathComponent("blob.bin")) == bytes)
    }

    @Test func executableBitRestored() throws {
        let r = try TempRepo()
        let path = r.url.appendingPathComponent("run.sh").path
        try r.write("run.sh", "#!/bin/sh\necho hi\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        let store = CheckpointStore(git: r.git)
        let cp = try store.create(label: "x")
        try r.remove("run.sh")
        try store.rewind(to: cp)
        let perms = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(perms.map { $0 & 0o111 != 0 } == true)
    }

    @Test func surviveGarbageCollection() throws {
        let r = try TempRepo()
        let store = CheckpointStore(git: r.git)
        try r.write("only-in-checkpoint.txt", "precious\n")
        let cp = try store.create(label: "gc")
        try r.remove("only-in-checkpoint.txt")
        try r.git.run(["gc", "-q", "--prune=now"])
        try store.rewind(to: cp)
        #expect(r.read("only-in-checkpoint.txt") == "precious\n")
    }
}
