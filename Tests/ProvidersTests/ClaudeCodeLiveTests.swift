import Foundation
import Testing
@testable import Providers

/// Runs the real `claude` (Haiku, a scratch folder) when KAIMARA_LIVE_CLAUDE=1:
/// one session, a permission prompt answered by the host, a second message
/// in the same process, and an interrupt. Skipped otherwise (it uses the
/// signed-in account).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["KAIMARA_LIVE_CLAUDE"] == "1"))
struct ClaudeCodeLiveTests {
    @Test func sessionWithPermissionAndInterrupt() async throws {
        let exe = try #require(ClaudeCodeProvider.locate())
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = ClaudeCodeProvider(executable: exe, workspace: dir)
        let asked = Box()
        p.permissionHandler = { req in asked.add(req.toolName); return .allow(remember: []) }

        // 1. A write needs permission; the host allows it.
        var events = try await collect(p.stream(ChatRequest(model: "haiku", messages: [.user("Create note.txt containing exactly: hello. Use the Write tool, then stop.")])))
        #expect(asked.names.contains("Write"))
        #expect((try? String(contentsOf: dir.appendingPathComponent("note.txt"), encoding: .utf8))?.contains("hello") == true)
        #expect(events.contains { if case .toolCall(let c) = $0 { return c.name == "Write" }; return false })
        #expect(events.contains { if case .stop = $0 { return true }; return false })
        let session = p.sessionID
        #expect(session != nil && p.isRunning)

        // 2. Same process, same session: it remembers.
        events = try await collect(p.stream(ChatRequest(model: "haiku", messages: [.user("What file did you just create? Answer with the file name only.")])))
        let text = events.compactMap { if case .textDelta(let t) = $0 { return t }; return nil }.joined()
        #expect(text.contains("note.txt"))
        #expect(p.sessionID == session)

        // 3. Interrupt a turn; the session survives for the next message.
        let stream = p.stream(ChatRequest(model: "haiku", messages: [.user("Count slowly from 1 to 200, one number per line.")]))
        let t = Task { var n = 0; for try await e in stream { if case .textDelta = e { n += 1; if n > 3 { break } } } }
        _ = try? await t.value
        events = try await collect(p.stream(ChatRequest(model: "haiku", messages: [.user("Reply with exactly: OK")])))
        #expect(events.compactMap { if case .textDelta(let t) = $0 { return t }; return nil }.joined().contains("OK"))
        p.shutdown()
    }
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var _names: [String] = []
    func add(_ s: String) { lock.withLock { _names.append(s) } }
    var names: [String] { lock.withLock { _names } }
}
