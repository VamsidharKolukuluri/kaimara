import Foundation

/// Subsequence fuzzy matching for the command palette.
///
/// A query matches when its characters appear in order in the candidate
/// (case-insensitive). The score rewards consecutive runs, matches at word
/// starts (after `/`, `_`, `-`, `.`, space or a lower->upper case change) and
/// matches in the file name rather than the directory.
public enum FuzzyMatch {
    public struct Result: Sendable, Equatable {
        public let score: Int
        /// UTF-16 offsets of matched characters in the candidate, for highlighting.
        public let positions: [Int]
    }

    public static func match(_ query: String, in candidate: String) -> Result? {
        let q = Array(query.lowercased().utf16).filter { $0 != 0x20 }
        if q.isEmpty { return Result(score: 0, positions: []) }
        let raw = Array(candidate.utf16)
        let c = Array(candidate.lowercased().utf16)
        guard c.count == raw.count, q.count <= c.count else { return nil }
        let nameStart = (candidate.utf16.lastIndex(of: 0x2F).map { candidate.utf16.distance(from: candidate.utf16.startIndex, to: $0) + 1 }) ?? 0

        func isBoundary(_ i: Int) -> Bool {
            if i == 0 { return true }
            let p = raw[i - 1]
            if [0x2F, 0x5F, 0x2D, 0x2E, 0x20].contains(p) { return true }
            let isLower = (0x61...0x7A).contains(p)
            let isUpper = (0x41...0x5A).contains(raw[i])
            return isLower && isUpper
        }

        // Greedy forward pass, then try to tighten each match toward word starts.
        var positions: [Int] = []
        var qi = 0
        var i = 0
        while i < c.count && qi < q.count {
            if c[i] == q[qi] { positions.append(i); qi += 1 }
            i += 1
        }
        guard qi == q.count else { return nil }
        // Prefer a later occurrence that starts inside the file name, if one exists.
        if let first = positions.first, first < nameStart, let alt = matchFrom(q, c, start: nameStart) {
            positions = alt
        }

        var score = 0
        var prev = -2
        for p in positions {
            score += 1
            if p == prev + 1 { score += 5 }
            if isBoundary(p) { score += 8 }
            if p >= nameStart { score += 2 }
            prev = p
        }
        // Shorter candidates and earlier first matches rank higher.
        score -= c.count / 8
        score -= (positions.first ?? 0) / 4
        return Result(score: score, positions: positions)
    }

    private static func matchFrom(_ q: [UInt16], _ c: [UInt16], start: Int) -> [Int]? {
        var out: [Int] = []
        var qi = 0, i = start
        while i < c.count && qi < q.count {
            if c[i] == q[qi] { out.append(i); qi += 1 }
            i += 1
        }
        return qi == q.count ? out : nil
    }

    /// Ranks `candidates` by score, best first; ties keep input order.
    public static func rank<T>(_ query: String, _ candidates: [T], limit: Int = 50, key: (T) -> String) -> [(T, Result)] {
        var scored: [(Int, T, Result)] = []
        for (n, item) in candidates.enumerated() {
            if let r = match(query, in: key(item)) { scored.append((n, item, r)) }
        }
        scored.sort { $0.2.score != $1.2.score ? $0.2.score > $1.2.score : $0.0 < $1.0 }
        return scored.prefix(limit).map { ($0.1, $0.2) }
    }
}
