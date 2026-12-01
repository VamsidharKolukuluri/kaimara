import Foundation

public struct DAPError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// A debug adapter running as a child process, spoken to over its standard
/// input and output with the Debug Adapter Protocol. Requests are awaited;
/// events and the adapter's own requests arrive through the handlers, on a
/// background queue.
public final class DAPClient: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock()
    private var framer = DAPFramer()
    private var seq = 0
    private var pending: [Int: CheckedContinuation<JSON, Error>] = [:]
    private var closed = false
    private var stderrText = ""

    /// An event from the adapter: its name and body.
    public var onEvent: (@Sendable (String, JSON) -> Void)?
    /// A request from the adapter (`runInTerminal`): return the response body, or nil to refuse.
    public var onRequest: (@Sendable (String, JSON) -> JSON?)?
    /// The adapter went away; with what it wrote to standard error, if anything.
    public var onClose: (@Sendable (String) -> Void)?

    public init(executable: URL, arguments: [String] = [], environment: [String: String]? = nil, directory: URL? = nil) {
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let directory { process.currentDirectoryURL = directory }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }

    public func start() throws {
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; self?.close(); return }
            self?.received(data)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            guard let self else { return }
            self.lock.lock()
            if self.stderrText.count < 20_000 { self.stderrText += String(decoding: data, as: UTF8.self) }
            self.lock.unlock()
        }
        try process.run()
    }

    /// Sends a request and returns the body of its response; a failed
    /// response throws with the adapter's message.
    public func request(_ command: String, _ arguments: JSON = .object([:])) async throws -> JSON {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSON, Error>) in
            lock.lock()
            if closed { lock.unlock(); c.resume(throwing: DAPError("The debugger is not running.")); return }
            seq += 1
            let n = seq
            pending[n] = c
            lock.unlock()
            write(["seq": .number(Double(n)), "type": "request", "command": .string(command), "arguments": arguments])
        }
    }

    public func stop() {
        if process.isRunning { process.terminate() }
        close()
    }

    private func write(_ message: JSON) {
        let data = DAPFramer.frame(message)
        // The adapter may have gone: a broken pipe must not take the app with it.
        try? input.fileHandleForWriting.write(contentsOf: data)
    }

    private func received(_ data: Data) {
        lock.lock()
        let messages = framer.append(data)
        lock.unlock()
        for raw in messages {
            guard let m = JSON.parse(raw) else { continue }
            switch m["type"].string {
            case "response":
                lock.lock()
                let c = m["request_seq"].int.flatMap { pending.removeValue(forKey: $0) }
                lock.unlock()
                if m["success"].bool == true {
                    c?.resume(returning: m["body"])
                } else {
                    let text = m["body"]["error"]["format"].string ?? m["message"].string ?? "The debugger refused \(m["command"].string ?? "a request")."
                    c?.resume(throwing: DAPError(text))
                }
            case "event":
                onEvent?(m["event"].string ?? "", m["body"])
            case "request":
                let body = onRequest?(m["command"].string ?? "", m["arguments"])
                lock.lock(); seq += 1; let n = seq; lock.unlock()
                write(["seq": .number(Double(n)), "type": "response", "request_seq": m["seq"], "command": m["command"],
                       "success": .bool(body != nil), "body": body ?? .object([:])])
            default: break
            }
        }
    }

    private func close() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let waiting = pending
        pending = [:]
        let text = stderrText
        lock.unlock()
        for c in waiting.values { c.resume(throwing: DAPError("The debugger stopped unexpectedly.")) }
        onClose?(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
