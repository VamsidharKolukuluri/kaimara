import Darwin
import Foundation
import Providers

/// A child process attached to a pseudo-terminal, so commands behave as they
/// do in a terminal (colours, progress bars, prompts) and their output can be
/// shown in one while it is also captured.
///
/// Output is read on a background thread until the terminal closes; the exit
/// status is collected with `waitpid`. If the command leaves a background job
/// holding the terminal open, reading stops shortly after the command itself
/// exits, so a stray daemon cannot hang the caller.
public final class PTYProcess: @unchecked Sendable {
    public private(set) var pid: pid_t = 0
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var status: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private let onOutput: @Sendable ([UInt8]) -> Void

    /// `onOutput` is called on a background thread, in order.
    public init(onOutput: @escaping @Sendable ([UInt8]) -> Void) { self.onOutput = onOutput }

    public func start(executable: String, arguments: [String], environment: [String: String],
                      directory: URL, cols: Int = 100, rows: Int = 30) throws {
        // Everything the child needs is prepared before fork: after it, only
        // async-signal-safe calls (chdir, execve, _exit).
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        let exe = strdup(executable), dir = strdup(directory.path)
        defer { argv.forEach { free($0) }; envp.forEach { free($0) }; free(exe); free(dir) }

        var size = winsize(ws_row: UInt16(clamping: max(rows, 2)), ws_col: UInt16(clamping: max(cols, 10)), ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1
        let child = forkpty(&master, nil, nil, &size)
        if child < 0 { throw WorkspaceError("could not open a terminal: \(String(cString: strerror(errno)))") }
        if child == 0 {
            // Ignored signals and the blocked mask survive exec: start clean so Ctrl-C works.
            for sig in [SIGINT, SIGTERM, SIGQUIT, SIGHUP, SIGPIPE, SIGTSTP, SIGTTIN, SIGTTOU, SIGCHLD] { _ = Darwin.signal(sig, SIG_DFL) }
            var none = sigset_t()
            sigemptyset(&none)
            _ = sigprocmask(SIG_SETMASK, &none, nil)
            _ = chdir(dir)
            _ = execve(exe, argv, envp)
            _exit(127)
        }
        let masterFD = master
        lock.lock(); pid = child; fd = masterFD; lock.unlock()
        let t = Thread { [self] in readLoop(master: masterFD, child: child) }
        t.name = "kaimara.pty"
        t.start()
    }

    /// The exit status: the code, or 128 + signal when killed.
    public func wait() async -> Int32 {
        await withCheckedContinuation { c in
            lock.lock()
            if let status { lock.unlock(); c.resume(returning: status); return }
            waiters.append(c)
            lock.unlock()
        }
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return status == nil && pid != 0 }

    /// Keystrokes or other input for the command.
    public func write(_ bytes: [UInt8]) {
        lock.lock(); let fd = self.fd; lock.unlock()
        guard fd >= 0 else { return }
        bytes.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { break }
            }
        }
    }

    public func resize(cols: Int, rows: Int) {
        lock.lock(); let fd = self.fd; lock.unlock()
        guard fd >= 0 else { return }
        var size = winsize(ws_row: UInt16(clamping: max(rows, 2)), ws_col: UInt16(clamping: max(cols, 10)), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &size)
    }

    /// Signals the command's whole process group (the shell and what it started).
    public func signal(_ sig: Int32) {
        lock.lock(); let pid = self.pid, done = status != nil; lock.unlock()
        guard pid > 0, !done else { return }
        if kill(-pid, sig) != 0 { kill(pid, sig) }
    }

    /// Ctrl-C, then SIGTERM and finally SIGKILL if the command ignores it.
    public func stop() {
        signal(SIGINT)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in
            signal(SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in signal(SIGKILL) }
        }
    }

    private func readLoop(master: Int32, child: pid_t) {
        var buf = [UInt8](repeating: 0, count: 65_536)
        var reaped: Int32?
        var giveUpAt: Date?
        while true {
            if reaped == nil {
                var st: Int32 = 0
                if waitpid(child, &st, WNOHANG) == child { reaped = st; giveUpAt = Date().addingTimeInterval(0.3) }
            }
            var p = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, 50)
            if r > 0 {
                let n = read(master, &buf, buf.count)
                if n > 0 { onOutput(Array(buf[0..<n])); continue }
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                break   // EOF, or EIO once every writer has closed the terminal
            }
            if r < 0 && errno != EINTR { break }
            if let giveUpAt, Date() > giveUpAt { break }
        }
        if reaped == nil {
            var st: Int32 = 0
            while waitpid(child, &st, 0) < 0 && errno == EINTR {}
            reaped = st
        }
        lock.lock()
        fd = -1
        close(master)
        let code = Self.exitCode(reaped ?? 0)
        status = code
        let w = waiters; waiters = []
        lock.unlock()
        w.forEach { $0.resume(returning: code) }
    }

    /// Decodes a `waitpid` status (WIFEXITED/WEXITSTATUS are macros Swift cannot see).
    static func exitCode(_ st: Int32) -> Int32 {
        let sig = st & 0x7f
        return sig == 0 ? (st >> 8) & 0xff : 128 + sig
    }
}

/// The outcome of a command the agent ran.
public struct CommandResult: Sendable, Equatable {
    public var status: Int32
    /// Plain text: stdout and stderr together, escape sequences removed.
    public var output: String
    public var timedOut = false
    public var stopped = false
    public init(status: Int32, output: String, timedOut: Bool = false, stopped: Bool = false) {
        self.status = status; self.output = output; self.timedOut = timedOut; self.stopped = stopped
    }
}

/// Runs the agent's shell commands. The app runs them in its terminal panel;
/// headless sessions use pipes.
public protocol CommandRunner: Sendable {
    func run(_ command: String, in root: URL, timeout: TimeInterval) async throws -> CommandResult
}

/// Pipes, no terminal: for tests and headless use.
public struct PipeCommandRunner: CommandRunner {
    public init() {}
    public func run(_ command: String, in root: URL, timeout: TimeInterval) async throws -> CommandResult {
        let r = try Workspace(root: root).runCommand(command, timeout: timeout)
        var out = r.stdoutString
        let err = r.stderrString
        if !err.isEmpty { out += (out.isEmpty || out.hasSuffix("\n") ? "" : "\n") + err }
        return CommandResult(status: r.status, output: out, timedOut: r.status == 124)
    }
}

public enum PTYCommand {
    /// The environment for agent commands: the app's, a usable PATH, a
    /// colour terminal, and no pagers (nobody is there to press q).
    public static func environment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for p in extra where !path.contains(p) { path.append(p) }
        env["PATH"] = path.joined(separator: ":")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Kaimara"
        env["PAGER"] = "cat"
        env["GIT_PAGER"] = "cat"
        env["MANPAGER"] = "cat"
        env["CLICOLOR"] = "1"
        // A separate Kaimara profile keeps its own CLI sign-ins (claude, codex).
        env.merge(KaimaraProfile.cliEnvironment) { _, new in new }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        return env
    }

    /// Runs `command` with zsh in a pseudo-terminal. `started` receives the
    /// process (to forward keystrokes or resize it); `output` receives raw
    /// bytes as they arrive. Cancelling the task stops the command.
    public static func run(_ command: String, in root: URL, timeout: TimeInterval, cols: Int = 100, rows: Int = 30,
                           started: @Sendable (PTYProcess) -> Void = { _ in },
                           output: @escaping @Sendable ([UInt8]) -> Void = { _ in }) async throws -> CommandResult {
        let captured = Captured()
        let process = PTYProcess { bytes in captured.append(bytes); output(bytes) }
        try process.start(executable: "/bin/zsh", arguments: ["-c", command], environment: environment(),
                          directory: root, cols: cols, rows: rows)
        started(process)
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            captured.timedOut = true
            process.stop()
        }
        let status = await withTaskCancellationHandler {
            await process.wait()
        } onCancel: {
            captured.stopped = true
            process.stop()
        }
        timer.cancel()
        return CommandResult(status: captured.timedOut ? 124 : status, output: TerminalText.plain(captured.bytes),
                             timedOut: captured.timedOut, stopped: captured.stopped)
    }

    private final class Captured: @unchecked Sendable {
        private let lock = NSLock()
        private var data: [UInt8] = []
        private var _timedOut = false, _stopped = false
        func append(_ b: [UInt8]) { lock.lock(); if data.count < 4_000_000 { data += b }; lock.unlock() }
        var bytes: [UInt8] { lock.lock(); defer { lock.unlock() }; return data }
        var timedOut: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _timedOut }
            set { lock.lock(); _timedOut = newValue; lock.unlock() }
        }
        var stopped: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _stopped }
            set { lock.lock(); _stopped = newValue; lock.unlock() }
        }
    }
}

/// Terminal output as plain text for the model: escape sequences removed,
/// carriage returns and backspaces applied (so a progress bar leaves only its
/// last state), CRLF turned into newlines.
public enum TerminalText {
    public static func plain(_ bytes: [UInt8]) -> String {
        plain(String(decoding: bytes, as: UTF8.self))
    }

    public static func plain(_ s: String) -> String {
        var lines: [String] = []
        var line: [Character] = []
        var col = 0
        var it = Array(s.unicodeScalars)[...]
        func put(_ ch: Character) {
            if col < line.count { line[col] = ch } else {
                while line.count < col { line.append(" ") }
                line.append(ch)
            }
            col += 1
        }
        func endLine() {
            var l = String(line)
            while l.last == " " { l.removeLast() }
            lines.append(l); line = []; col = 0
        }
        while let u = it.popFirst() {
            switch u {
            case "\u{1B}":
                guard let next = it.popFirst() else { break }
                switch next {
                case "[":   // CSI: parameters, intermediates, one final byte
                    var params = ""
                    while let c = it.popFirst() {
                        if (0x40...0x7E).contains(c.value) {
                            if c == "K" {   // erase in line
                                let mode = Int(params) ?? 0
                                if mode == 0 { line = Array(line.prefix(col)) }
                                else if mode == 2 { line = [] }
                            } else if c == "G" {   // cursor to column
                                col = max(0, (Int(params) ?? 1) - 1)
                            }
                            break
                        }
                        params.unicodeScalars.append(c)
                    }
                case "]", "P", "_", "^", "X":   // OSC / DCS / APC / PM / SOS: up to BEL or ST
                    while let c = it.popFirst() {
                        if c == "\u{07}" { break }
                        if c == "\u{1B}", it.first == "\\" { it.removeFirst(); break }
                    }
                case "(", ")", "*", "+", "#", "%":
                    _ = it.popFirst()
                default:
                    break
                }
            case "\r":
                if it.first == "\n" { it.removeFirst(); endLine() } else { col = 0 }
            case "\n":
                endLine()
            case "\u{08}":
                col = max(0, col - 1)
            case "\t":
                put("\t")
            default:
                if u.value < 0x20 || u.value == 0x7F { continue }
                put(Character(u))
            }
        }
        if !line.isEmpty { endLine() }
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }
}
