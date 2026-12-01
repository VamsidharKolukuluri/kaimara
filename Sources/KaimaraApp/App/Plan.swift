import Agent
import Foundation
import Providers
import SwiftUI

/// Free or Pro. Pro is not for sale yet: until it is, the plan is a switch in
/// Settings, so both can be tried. Free shows one tip or sponsor line while
/// the agent works; Pro shows none and opens the usage meter.
@MainActor
final class PlanStore: ObservableObject {
    static let shared = PlanStore()
    enum Plan: String { case free, pro }

    /// Checks run on the free plan and leave the real setting alone.
    private static let fixed = ProcessInfo.processInfo.environment["KAIMARA_BENCH"] != nil
    @Published var plan: Plan = fixed ? .free : Plan(rawValue: UserDefaults.standard.string(forKey: "kaimara.plan") ?? "") ?? .free {
        didSet { if !Self.fixed { UserDefaults.standard.set(plan.rawValue, forKey: "kaimara.plan") } }
    }
    var isPro: Bool { plan == .pro }

    /// Sponsors, when there are any: a JSON list beside the other settings. No network is involved.
    static var sponsorsFile: URL { KaimaraProfile.supportDirectory.appendingPathComponent("sponsors.json") }
    private var turn = Int.random(in: 0..<SponsorLine.house.count)

    /// The line for a prompt that is starting now; nil on Pro.
    func nextSponsorLine() -> SponsorLine? {
        guard !isPro else { return nil }
        turn += 1
        return SponsorLine.pick(SponsorLine.lines(from: Self.fixed ? nil : Self.sponsorsFile), turn: turn)
    }
}
