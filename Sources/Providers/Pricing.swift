import Foundation

/// Per-million-token prices for one model family.
public struct ModelPrice: Sendable, Equatable, Codable {
    /// Matched against the model id: exact match first, then longest prefix.
    public var model: String
    public var inputPerMTok: Double
    public var outputPerMTok: Double
    public var cacheReadPerMTok: Double?
    public var cacheWritePerMTok: Double?

    public init(model: String, input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
        self.model = model; inputPerMTok = input; outputPerMTok = output
        cacheReadPerMTok = cacheRead; cacheWritePerMTok = cacheWrite
    }
}

/// A configurable price table. The app writes the defaults to
/// `~/Library/Application Support/Kaimara/prices.json` on first launch; edit
/// that file to correct or add prices. Unknown models report no cost.
public struct PriceTable: Sendable, Equatable, Codable {
    public var prices: [ModelPrice]
    public init(prices: [ModelPrice]) { self.prices = prices }

    public func price(for model: String) -> ModelPrice? {
        let m = model.lowercased()
        if let exact = prices.first(where: { $0.model.lowercased() == m }) { return exact }
        return prices.filter { m.hasPrefix($0.model.lowercased()) }.max { $0.model.count < $1.model.count }
    }

    /// Estimated USD cost; nil if the model is not in the table. A cost
    /// reported by the provider itself always wins.
    public func cost(of usage: Usage, model: String) -> Double? {
        if let reported = usage.reportedCostUSD { return reported }
        guard let p = price(for: model) else { return nil }
        let m = 1_000_000.0
        return Double(usage.inputTokens) * p.inputPerMTok / m
            + Double(usage.outputTokens) * p.outputPerMTok / m
            + Double(usage.cacheReadTokens) * (p.cacheReadPerMTok ?? p.inputPerMTok) / m
            + Double(usage.cacheWriteTokens) * (p.cacheWritePerMTok ?? p.inputPerMTok) / m
    }

    public static func load(from url: URL) throws -> PriceTable {
        try JSONDecoder().decode(PriceTable.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try enc.encode(self).write(to: url, options: .atomic)
    }

    /// Defaults as of November 2026 (USD per million tokens). Verify against
    /// each provider's pricing page; these are estimates for the meter only.
    public static let defaults = PriceTable(prices: [
        ModelPrice(model: "claude-opus-5-5", input: 4, output: 20, cacheRead: 0.20, cacheWrite: 5),
        ModelPrice(model: "claude-opus-5", input: 5, output: 25, cacheRead: 0.50, cacheWrite: 6.25),
        ModelPrice(model: "claude-opus-4", input: 5, output: 25, cacheRead: 0.50, cacheWrite: 6.25),
        ModelPrice(model: "claude-sonnet-5-5", input: 2, output: 10, cacheRead: 0.10, cacheWrite: 2.50),
        ModelPrice(model: "claude-sonnet-5", input: 2, output: 10, cacheRead: 0.20, cacheWrite: 2.50),
        ModelPrice(model: "claude-sonnet-4", input: 3, output: 15, cacheRead: 0.30, cacheWrite: 3.75),
        ModelPrice(model: "claude-haiku-5-5", input: 0.10, output: 0.50, cacheRead: 0.01),
        ModelPrice(model: "claude-haiku-4-5", input: 1, output: 5, cacheRead: 0.10, cacheWrite: 1.25),
        ModelPrice(model: "claude-fable-5-2", input: 8, output: 40, cacheRead: 0.20),
        ModelPrice(model: "gpt-4o-mini", input: 0.15, output: 0.60, cacheRead: 0.075),
        ModelPrice(model: "gpt-4o", input: 2.50, output: 10, cacheRead: 1.25),
        ModelPrice(model: "gpt-4.1-mini", input: 0.40, output: 1.60, cacheRead: 0.10),
        ModelPrice(model: "gpt-4.1", input: 2, output: 8, cacheRead: 0.50),
        ModelPrice(model: "gpt-5-mini", input: 0.25, output: 2, cacheRead: 0.025),
        ModelPrice(model: "gpt-5", input: 1.25, output: 10, cacheRead: 0.125),
        ModelPrice(model: "deepseek-chat", input: 0.27, output: 1.10, cacheRead: 0.07),
        ModelPrice(model: "deepseek-reasoner", input: 0.55, output: 2.19, cacheRead: 0.14),
        ModelPrice(model: "gemini-2.5-pro", input: 1.25, output: 10, cacheRead: 0.31),
        ModelPrice(model: "gemini-2.5-flash", input: 0.30, output: 2.50, cacheRead: 0.075),
        ModelPrice(model: "demo", input: 0, output: 0),
    ])
}
