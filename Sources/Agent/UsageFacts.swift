import Foundation
import Providers

/// How much a model can hold in one conversation, for the context meter.
public enum ContextWindow {
    /// Tokens, by model-id prefix (longest match wins); nil when unknown.
    public static func tokens(for model: String) -> Int? {
        let m = model.lowercased()
        let table: [(String, Int)] = [
            ("claude", 200_000), ("gpt-4o", 128_000), ("gpt-4.1", 1_000_000), ("gpt-5", 400_000),
            ("o3", 200_000), ("o4", 200_000), ("gemini", 1_000_000), ("deepseek", 128_000), ("grok", 256_000),
        ]
        return table.filter { m.hasPrefix($0.0) }.max { $0.0.count < $1.0.count }?.1
    }

    /// What the last request filled: everything sent in, cached or not.
    public static func filled(by usage: Usage) -> Int {
        usage.inputTokens + usage.cacheReadTokens + usage.cacheWriteTokens
    }
}

/// Playful, rough translations of token counts into everyday things. The
/// figures are order-of-magnitude estimates from public statements about
/// data-centre use per query; they are for fun, not for accounting.
public enum UsageFacts {
    /// Millilitres of cooling water: about a third of a millilitre per thousand
    /// generated tokens, a tenth of that for tokens read.
    public static func waterML(_ usage: Usage) -> Double {
        Double(usage.outputTokens) / 1000 * 0.3
            + Double(usage.inputTokens + usage.cacheWriteTokens) / 1000 * 0.03
            + Double(usage.cacheReadTokens) / 1000 * 0.003
    }

    /// Watt-hours of electricity, on the same footing.
    public static func energyWh(_ usage: Usage) -> Double {
        Double(usage.outputTokens) / 1000 * 0.3
            + Double(usage.inputTokens + usage.cacheWriteTokens) / 1000 * 0.03
            + Double(usage.cacheReadTokens) / 1000 * 0.003
    }

    public static func water(_ ml: Double) -> String {
        let amount = ml < 1 ? "less than 1 ml" : ml < 1000 ? "about \(Int(ml.rounded())) ml" : String(format: "about %.1f litres", ml / 1000)
        let like: String = switch ml {
        case ..<1: "a few drops"
        case ..<8: "a teaspoon"
        case ..<45: "an espresso"
        case ..<350: "a glass"
        case ..<1200: "a bottle"
        default: "\(Int((ml / 1000).rounded())) bottles"
        }
        return "\(amount) of water (\(like))"
    }

    public static func energy(_ wh: Double) -> String {
        let amount = wh < 1 ? "less than 1 Wh" : wh < 1000 ? "about \(Int(wh.rounded())) Wh" : String(format: "about %.1f kWh", wh / 1000)
        // An LED bulb draws about 10 W; a phone battery holds about 15 Wh.
        let like: String = switch wh {
        case ..<1: "an LED bulb for a few minutes"
        case ..<15: "an LED bulb for \(max(1, Int((wh / 10 * 60).rounded() / 10) * 10)) minutes"
        case ..<150: "\(max(1, Int((wh / 15).rounded()))) phone charge\(wh < 22 ? "" : "s")"
        default: "a laptop for \(max(1, Int((wh / 50).rounded()))) hours"
        }
        return "\(amount) of electricity (\(like))"
    }

    public static func tokens(_ n: Int) -> String {
        n < 1000 ? "\(n)" : n < 1_000_000 ? String(format: "%.1fk", Double(n) / 1000) : String(format: "%.2fM", Double(n) / 1_000_000)
    }

    public static func dollars(_ d: Double) -> String {
        d < 0.01 ? String(format: "$%.4f", d) : String(format: "$%.2f", d)
    }
}

/// One line shown under the working status on the free plan: a tip about
/// Kaimara, or a sponsor's message. Chosen without looking at anything the
/// user wrote: nothing about their code or prompts leaves the app for it.
public struct SponsorLine: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Codable { case tip, sponsored }
    public var kind: Kind
    public var text: String
    /// Opened in the browser on a click; tips have none.
    public var link: String?

    public init(kind: Kind, text: String, link: String? = nil) { self.kind = kind; self.text = text; self.link = link }

    public var label: String { kind == .tip ? "Tip" : "Sponsored" }

    /// Kaimara's own lines, shown until there are sponsors.
    public static let house: [SponsorLine] = [
        .init(kind: .tip, text: "⇧⌘T traces the file: every step, forwards and backwards."),
        .init(kind: .tip, text: "Right-click beside a line number for a breakpoint that waits for a condition."),
        .init(kind: .tip, text: "⌘R runs the file. A missing language installs itself."),
        .init(kind: .tip, text: "⌥↑ and ⌥↓ move the line; ⇧⌥↓ duplicates it."),
        .init(kind: .tip, text: "@ in the prompt attaches a file to your question."),
        .init(kind: .tip, text: "Esc stops the turn; every edit can be reviewed and rewound."),
        .init(kind: .tip, text: "Kaimara Pro puts the usual status back here, and adds the usage meter."),
    ]

    /// The lines to rotate through: sponsors from `file` when it holds any
    /// (a JSON array of lines), mixed one-to-one with the house tips.
    public static func lines(from file: URL?) -> [SponsorLine] {
        guard let file, let data = try? Data(contentsOf: file),
              let sponsors = try? JSONDecoder().decode([SponsorLine].self, from: data) else { return house }
        let real = sponsors.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty && $0.text.count <= 90 }
        guard !real.isEmpty else { return house }
        var out: [SponsorLine] = []
        for i in 0..<max(real.count, house.count) {
            out.append(real[i % real.count])
            out.append(house[i % house.count])
        }
        return out
    }

    /// The line for the `turn`-th prompt: a new one each time, in order, round again at the end.
    public static func pick(_ lines: [SponsorLine], turn: Int) -> SponsorLine? {
        lines.isEmpty ? nil : lines[((turn % lines.count) + lines.count) % lines.count]
    }
}
