import Foundation
import Testing
@testable import GitKit

private func c(_ oid: String, _ parents: String...) -> GraphCommit {
    GraphCommit(oid: oid, parents: parents, author: "a", date: Date(timeIntervalSince1970: 0), subject: oid, refs: [])
}

private func lanes(_ rows: some Collection<GraphRow>) -> [Int] { rows.map(\.lane) }

@Suite struct GraphLayoutTests {
    @Test func linearHistoryIsOneLane() {
        var g = GraphLayout()
        g.append([c("d", "c"), c("c", "b"), c("b", "a"), c("a")])
        #expect(lanes(g.rows) == [0, 0, 0, 0])
        #expect(g.rows.allSatisfy { $0.passThrough.isEmpty })
        #expect(g.rows[0].incoming.isEmpty, "branch tip has nothing above")
        #expect(g.rows[3].outgoing.isEmpty, "root has nothing below")
        #expect(g.openLaneCount == 0)
    }

    @Test func branchAndMerge() {
        //   m        merge of b2 into main
        //   |\
        //   | b2
        //   c |
        //   | b1
        //   |/
        //   a
        var g = GraphLayout()
        g.append([c("m", "c", "b2"), c("b2", "b1"), c("c", "a"), c("b1", "a"), c("a")])
        #expect(lanes(g.rows) == [0, 1, 0, 1, 0])
        let m = g.rows[0]
        #expect(m.outgoing.map(\.lane) == [0, 1])
        #expect(g.rows[1].passThrough.map(\.lane) == [0])
        // At the fork point both lanes converge into a.
        let a = g.rows[4]
        #expect(Set(a.incoming.map(\.lane)) == [0, 1])
        #expect(a.lane == 0)
        #expect(m.outgoing[1].color != m.outgoing[0].color)
    }

    @Test func octopusMerge() {
        var g = GraphLayout()
        g.append([c("o", "a", "b", "c"), c("c", "r"), c("b", "r"), c("a", "r"), c("r")])
        #expect(g.rows[0].outgoing.map(\.lane) == [0, 1, 2])
        #expect(g.rows[1].lane == 2 && g.rows[2].lane == 1 && g.rows[3].lane == 0)
        #expect(Set(g.rows[4].incoming.map(\.lane)) == [0, 1, 2])
        #expect(g.rows.map(\.width).max() == 3)
    }

    @Test func multipleRoots() {
        // Two unrelated histories merged together.
        var g = GraphLayout()
        g.append([c("m", "x", "y"), c("y"), c("x")])
        #expect(g.rows[1].lane == 1 && g.rows[1].outgoing.isEmpty)
        #expect(g.rows[2].lane == 0 && g.rows[2].passThrough.isEmpty)
        #expect(g.openLaneCount == 0)
    }

    @Test func independentTipsReuseFreedLanes() {
        // Two branch tips; the second tip's lane is freed and reused later.
        var g = GraphLayout()
        g.append([c("t1", "a"), c("t2", "b"), c("b", "a"), c("a", "z"), c("t3", "z"), c("z")])
        #expect(lanes(g.rows) == [0, 1, 1, 0, 1, 0])
    }

    @Test func crossingBranches() {
        // Merge whose second parent is already waiting in another lane.
        var g = GraphLayout()
        g.append([c("m1", "a", "b"), c("m2", "b", "a"), c("a", "r"), c("b", "r"), c("r")])
        let m2 = g.rows[1]
        #expect(m2.lane == 2)
        #expect(Set(m2.outgoing.map(\.lane)) == [0, 1], "both parents join existing lanes")
        #expect(g.rows[2].lane == 0 && g.rows[3].lane == 1)
    }

    @Test func pageBoundaryStability() {
        let commits = [c("m", "c", "b2"), c("b2", "b1"), c("c", "a"), c("t", "a"), c("b1", "a"), c("a", "r"), c("r")]
        var whole = GraphLayout()
        whole.append(commits)
        for split in 1..<commits.count {
            var paged = GraphLayout()
            let first = Array(paged.append(Array(commits[..<split])))
            paged.append(Array(commits[split...]))
            #expect(paged.rows == whole.rows, "split at \(split)")
            #expect(Array(paged.rows[..<split]) == first, "earlier rows never change")
        }
    }

    @Test func decorations() {
        let labels = Git.parseDecorations("HEAD -> refs/heads/main, refs/remotes/origin/main, refs/remotes/origin/HEAD, tag: refs/tags/v1.0, refs/kaimara/checkpoints/3")
        #expect(labels == [RefLabel(kind: .head, name: "HEAD"), RefLabel(kind: .branch, name: "main"),
                           RefLabel(kind: .remote, name: "origin/main"), RefLabel(kind: .tag, name: "v1.0"),
                           RefLabel(kind: .checkpoint, name: "#3")])
        #expect(Git.parseDecorations("HEAD") == [RefLabel(kind: .head, name: "HEAD")])
    }
}

@Suite struct HistoryTests {
    @Test func realRepositoryHistoryAndDetails() throws {
        let r = try TempRepo()
        try r.git.createBranch("feature")
        try r.write("f.txt", "feature\n"); try r.git.stage(paths: ["f.txt"]); try r.git.commit(message: "feature work")
        try r.git.switchBranch("main")
        try r.write("m.txt", "main\n"); try r.git.stage(paths: ["m.txt"]); try r.git.commit(message: "main work")
        try r.git.run(["merge", "-q", "--no-ff", "-m", "Merge feature", "feature"])
        try r.git.run(["tag", "v1"])
        try CheckpointStore(git: r.git).create(label: "cp")

        let all = try r.git.history()
        #expect(all.count == 4)
        #expect(all[0].subject == "Merge feature" && all[0].isMerge)
        #expect(all[0].refs.contains(RefLabel(kind: .tag, name: "v1")))
        #expect(all[0].refs.contains(RefLabel(kind: .branch, name: "main")))
        #expect(!all.flatMap(\.refs).contains { $0.kind == .checkpoint }, "checkpoints hidden by default")
        var g = GraphLayout(); g.append(all)
        #expect(g.rows.map(\.width).max() == 2)

        let withCP = try r.git.history(HistoryQuery(showCheckpoints: true))
        #expect(withCP.count == 5)
        #expect(withCP.flatMap(\.refs).contains { $0.kind == .checkpoint })

        // Paging.
        let p1 = try r.git.history(skip: 0, limit: 2), p2 = try r.git.history(skip: 2, limit: 2)
        #expect((p1 + p2).map(\.oid) == all.map(\.oid))

        // Details and per-file diff.
        let feature = try #require(all.first { $0.subject == "feature work" })
        let d = try r.git.commitDetails(feature.oid)
        #expect(d.message == "feature work" && d.files == [FileChange(status: .added, path: "f.txt")])
        let diff = try #require(try r.git.commitDiff(feature.oid, parent: d.parents.first, path: "f.txt"))
        #expect(diff.isNewFile && diff.hunks[0].addedCount == 1)
        let root = try #require(all.last)
        let rd = try r.git.commitDetails(root.oid)
        #expect(rd.parents.isEmpty && Set(rd.files.map(\.path)) == ["README.md", "src/app.txt"])
        #expect(try r.git.commitDiff(root.oid, parent: nil, path: "README.md")?.isNewFile == true)

        // Search by message, author, hash.
        #expect(try r.git.searchHistory("FEATURE").map(\.subject).contains("feature work"))
        #expect(try r.git.searchHistory("Test").count == 4)
        #expect(try r.git.searchHistory(String(feature.oid.prefix(8))).first?.oid == feature.oid)

        // Branch here + detached checkout.
        try r.git.createBranch("from-root", at: root.oid)
        #expect(try r.git.branches().map(\.name).contains("from-root"))
        try r.git.checkoutDetached(root.oid)
        #expect(r.git.currentBranch() == nil && r.git.headCommit() == root.oid)
    }

    @Test func emptyRepository() throws {
        let r = try TempRepo(commitInitial: false)
        #expect(try r.git.history().isEmpty)
        #expect(try r.git.searchHistory("x").isEmpty)
    }
}
