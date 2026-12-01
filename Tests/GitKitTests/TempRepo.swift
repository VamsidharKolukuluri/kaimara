import Foundation
@testable import GitKit

/// A throwaway git repository in the temp directory with a fixed identity.
final class TempRepo {
    let url: URL
    let git: Git

    init(commitInitial: Bool = true) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kaimara-test-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        git = Git(root: url)
        try git.run(["init", "-q", "-b", "main"])
        try git.run(["config", "user.name", "Test"])
        try git.run(["config", "user.email", "test@example.com"])
        try git.run(["config", "commit.gpgsign", "false"])
        if commitInitial {
            try write("README.md", "# Demo\n")
            try write("src/app.txt", "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n")
            try git.run(["add", "-A"])
            try git.run(["commit", "-q", "-m", "initial"])
        }
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ path: String, _ text: String) throws {
        let f = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: f)
    }

    func read(_ path: String) -> String? {
        (try? Data(contentsOf: url.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(path).path)
    }

    func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: url.appendingPathComponent(path))
    }

    /// Raw bytes of the index file, to prove an operation did not rewrite it.
    func indexBytes() -> Data? {
        try? Data(contentsOf: url.appendingPathComponent(".git/index"))
    }
}
