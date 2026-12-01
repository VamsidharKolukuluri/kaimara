import Foundation

/// A release of the app, as the site's `updates.json` describes it.
public struct AppRelease: Equatable, Sendable {
    public let version: String
    /// Where the new version is downloaded from (https only).
    public let download: URL
    /// What changed, one short line each.
    public let notes: [String]
    /// The oldest macOS it runs on, when the feed says.
    public let minimumSystem: String?
}

/// Reading the update feed and deciding whether it offers anything.
/// The feed is one small JSON object:
/// `{"version": "0.3", "url": "https://…/Kaimara-0.3.dmg", "notes": ["…"], "minimumSystem": "14.0"}`
public enum UpdateFeed {
    public static func parse(_ data: Data) -> AppRelease? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = (o["version"] as? String)?.trimmingCharacters(in: .whitespaces), !numbers(version).isEmpty,
              let link = o["url"] as? String, let url = URL(string: link), url.scheme == "https", url.host != nil else { return nil }
        let notes = (o["notes"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return AppRelease(version: version, download: url, notes: Array(notes.prefix(8)), minimumSystem: o["minimumSystem"] as? String)
    }

    /// The release to tell the user about: newer than the running one, able
    /// to run on this macOS, and not one they chose to skip.
    public static func offer(feed: Data, running: String, system: String, skipped: String? = nil) -> AppRelease? {
        guard let release = parse(feed), isNewer(release.version, than: running), release.version != skipped else { return nil }
        if let needs = release.minimumSystem, isNewer(needs, than: system) { return nil }
        return release
    }

    /// Dotted numbers compared piece by piece: 0.10 is newer than 0.9, and 1.0 equals 1.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        let x = numbers(a), y = numbers(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// The numeric pieces of a version; anything after them ("-beta", a git hash) is ignored.
    static func numbers(_ version: String) -> [Int] {
        var out: [Int] = []
        for piece in version.split(separator: ".", omittingEmptySubsequences: false) {
            let digits = piece.prefix(while: \.isNumber)
            guard let n = Int(digits) else { break }
            out.append(n)
            if digits.count != piece.count { break }
        }
        return out
    }
}
