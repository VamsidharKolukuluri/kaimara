import Testing
@testable import EditorCore

@Suite struct FuzzyMatchTests {
    @Test func subsequenceRequired() {
        #expect(FuzzyMatch.match("abc", in: "a_b_c") != nil)
        #expect(FuzzyMatch.match("acb", in: "abc") == nil)
        #expect(FuzzyMatch.match("", in: "anything")?.score == 0)
        #expect(FuzzyMatch.match("ABC", in: "xabcx") != nil, "case-insensitive")
    }

    @Test func prefersFileNameAndWordStarts() {
        let files = ["Sources/GitKit/Graph.swift", "Sources/Agent/Workspace.swift", "Tests/GitKitTests/GraphTests.swift", "docs/great-reading-and-plans.md"]
        let ranked = FuzzyMatch.rank("graph", files) { $0 }.map(\.0)
        #expect(ranked.first == "Sources/GitKit/Graph.swift")
        #expect(!ranked.contains("Sources/Agent/Workspace.swift"))
        let camel = FuzzyMatch.rank("as", ["Sources/Agent/AgentSession.swift", "Sources/abs.swift"]) { $0 }.map(\.0)
        #expect(camel.first == "Sources/Agent/AgentSession.swift")
    }

    @Test func positionsAreInOrder() throws {
        let r = try #require(FuzzyMatch.match("gks", in: "GitKit/Status.swift"))
        #expect(r.positions == r.positions.sorted())
        #expect(r.positions.count == 3)
    }
}
