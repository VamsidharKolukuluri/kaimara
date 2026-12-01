import Foundation
import Providers

/// A saved agent conversation: what the model saw (`messages`) and what the
/// panel showed (`transcript`), so it can be resumed later.
public struct Conversation: Codable, Identifiable, Sendable, Equatable {
    public enum Entry: Codable, Sendable, Equatable {
        case user(String)
        case assistant(String)
        case tool(ToolCall, ToolOutput?)
        case error(String)
        /// A turn's review card (its hunks live in git; only the note is kept).
        case changes(turn: Int, files: [String])
    }

    public var id: UUID
    public var title: String
    public var created: Date
    public var updated: Date
    public var providerID: String
    public var model: String
    public var turns: Int
    public var messages: [ChatMessage]
    public var transcript: [Entry]
    /// Claude Code's own session id, so a resumed conversation continues there.
    public var externalSessionID: String?

    public init(id: UUID = UUID(), title: String, created: Date = Date(), updated: Date = Date(), providerID: String,
                model: String, turns: Int, messages: [ChatMessage], transcript: [Entry]) {
        self.id = id; self.title = title; self.created = created; self.updated = updated; self.providerID = providerID
        self.model = model; self.turns = turns; self.messages = messages; self.transcript = transcript
    }

    /// A title from the first thing the user asked.
    public static func title(from prompt: String) -> String {
        let one = prompt.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return one.count > 60 ? String(one.prefix(57)) + "…" : (one.isEmpty ? "Conversation" : one)
    }
}

/// Saved conversations for one project, newest first, as JSON files under
/// Application Support/Kaimara/conversations/<project hash>/.
public struct ConversationStore: Sendable {
    public let directory: URL
    public var limit = 100

    public init(directory: URL) { self.directory = directory }

    public init(project: URL) {
        var h: UInt64 = 1469598103934665603
        for b in project.resolvingSymlinksInPath().standardizedFileURL.path.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        self.init(directory: KaimaraProfile.supportDirectory.appendingPathComponent("conversations/" + String(h, radix: 36)))
    }

    public struct Summary: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var title: String
        public var updated: Date
        public var turns: Int
    }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    public func save(_ c: Conversation) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        try enc.encode(c).write(to: url(c.id), options: .atomic)
        try prune()
    }

    public func load(_ id: UUID) throws -> Conversation {
        let dec = JSONDecoder()
        return try dec.decode(Conversation.self, from: Data(contentsOf: url(id)))
    }

    public func delete(_ id: UUID) { try? FileManager.default.removeItem(at: url(id)) }

    /// Newest first. Unreadable files are skipped.
    public func list() -> [Summary] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { f -> Summary? in
            guard let id = UUID(uuidString: f.deletingPathExtension().lastPathComponent), let c = try? load(id) else { return nil }
            return Summary(id: c.id, title: c.title, updated: c.updated, turns: c.turns)
        }
        .sorted { $0.updated > $1.updated }
    }

    /// Keeps the newest `limit` conversations.
    private func prune() throws {
        let all = list()
        for s in all.dropFirst(limit) { delete(s.id) }
    }
}
