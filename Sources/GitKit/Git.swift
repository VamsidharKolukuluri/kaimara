import Foundation

public struct GitError: Error, CustomStringConvertible, Sendable {
    public let arguments: [String]
    public let status: Int32
    public let stderr: String
    public var description: String {
        "git \(arguments.joined(separator: " ")) failed (\(status)): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

/// Thin, synchronous wrapper around the `git` executable for one repository.
///
/// Every call is a separate `git` process; callers should hop off the main
/// thread. Output is parsed from machine-readable formats (porcelain v2, `-z`,
/// custom `--format` strings) rather than human output.
public struct Git: Sendable {
    public let root: URL
    public let executable: URL

    public init(root: URL, executable: URL? = nil) {
        self.root = root.standardizedFileURL
        self.executable = executable ?? ProcessRunner.which("git") ?? URL(fileURLWithPath: "/usr/bin/git")
    }

    /// Runs git and returns the raw result without checking the exit status.
    @discardableResult
    public func runRaw(_ args: [String], stdin: Data? = nil, env: [String: String] = [:]) throws -> ProcessResult {
        var environment = ProcessInfo.processInfo.environment
        // Keep output stable and never block on a pager, editor or credential prompt.
        environment["GIT_PAGER"] = "cat"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_EDITOR"] = "true"
        environment["LC_ALL"] = "C"
        // Read-only commands like `status` must not refresh .git/index: that
        // write fires a file event, which would trigger another status, forever.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (k, v) in env { environment[k] = v }
        return try ProcessRunner.run(executable, arguments: ["-c", "core.quotepath=off"] + args,
                                     currentDirectory: root, environment: environment, stdin: stdin)
    }

    /// Runs git and throws `GitError` on a non-zero exit status.
    @discardableResult
    public func run(_ args: [String], stdin: Data? = nil, env: [String: String] = [:]) throws -> String {
        let r = try runRaw(args, stdin: stdin, env: env)
        guard r.status == 0 else { throw GitError(arguments: args, status: r.status, stderr: r.stderrString) }
        return r.stdoutString
    }

    public func trimmed(_ args: [String], env: [String: String] = [:]) throws -> String {
        try run(args, env: env).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The top-level directory of the repository containing `url`, or nil.
    public static func discoverRoot(from url: URL) -> URL? {
        let git = Git(root: url)
        guard let r = try? git.runRaw(["rev-parse", "--show-toplevel"]), r.status == 0 else { return nil }
        let path = r.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: path)
    }

    public static func initRepository(at url: URL) throws -> Git {
        let git = Git(root: url)
        try git.run(["init", "-q"])
        return git
    }

    /// Absolute path of the git directory (handles worktrees and `.git` files).
    public func gitDirectory() throws -> URL {
        let p = try trimmed(["rev-parse", "--absolute-git-dir"])
        return URL(fileURLWithPath: p)
    }

    /// HEAD commit id, or nil on an unborn branch.
    public func headCommit() -> String? {
        guard let r = try? runRaw(["rev-parse", "--verify", "-q", "HEAD"]), r.status == 0 else { return nil }
        return r.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
