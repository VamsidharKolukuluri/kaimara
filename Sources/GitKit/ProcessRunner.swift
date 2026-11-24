import Foundation

/// Result of running a child process to completion.
public struct ProcessResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data
    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

/// Runs a process with optional stdin, draining stdout and stderr concurrently
/// so a chatty child can never deadlock on a full pipe.
public enum ProcessRunner {
    public static func run(
        _ executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        stdin: Data? = nil,
        timeout: TimeInterval? = nil
    ) throws -> ProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        if let environment { process.environment = environment }

        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe: Pipe? = stdin != nil ? Pipe() : nil
        process.standardInput = inPipe ?? FileHandle.nullDevice

        let group = DispatchGroup()
        let box = OutputBox()
        // Dedicated threads, not GCD: callers may block a Swift-concurrency or
        // GCD worker in `group.wait()`, and when every worker is blocked GCD
        // will not start the readers, which then deadlocks.
        group.enter()
        Thread.detachNewThread {
            box.setOut(outPipe.fileHandleForReading.readDataToEndOfFile()); group.leave()
        }
        group.enter()
        Thread.detachNewThread {
            box.setErr(errPipe.fileHandleForReading.readDataToEndOfFile()); group.leave()
        }

        try process.run()
        if let inPipe, let stdin {
            Thread.detachNewThread {
                try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        }

        var timedOut = false
        if let timeout {
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning && Date() < deadline { usleep(10_000) }
            if process.isRunning {
                timedOut = true
                process.terminate()
            }
        }
        process.waitUntilExit()
        group.wait()
        let status: Int32 = timedOut ? 124 : process.terminationStatus
        return ProcessResult(status: status, stdout: box.out, stderr: box.err)
    }

    /// Locates an executable by name on PATH plus the usual Homebrew and system
    /// locations (an app launched from Finder gets a minimal PATH).
    public static func which(_ name: String, extraPaths: [String] = []) -> URL? {
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        dirs += extraPaths
        dirs += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
                 NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.claude/local"]
        for dir in dirs {
            let path = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _out = Data(), _err = Data()
    func setOut(_ d: Data) { lock.lock(); _out = d; lock.unlock() }
    func setErr(_ d: Data) { lock.lock(); _err = d; lock.unlock() }
    var out: Data { lock.lock(); defer { lock.unlock() }; return _out }
    var err: Data { lock.lock(); defer { lock.unlock() }; return _err }
}
