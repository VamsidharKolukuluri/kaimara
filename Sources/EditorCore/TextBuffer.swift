import Foundation

/// Line-oriented helpers over an immutable snapshot of a document.
///
/// All offsets are UTF-16 code units, the unit `NSString`, `NSTextView` and
/// `NSRange` use, so results can be handed straight to AppKit.
public struct LineIndex: Sendable, Equatable {
    /// UTF-16 offset of the first character of every line. Always starts with 0.
    public private(set) var lineStarts: [Int]
    public private(set) var length: Int

    public init(_ text: String) { self.init(ns: text as NSString) }

    public init(ns: NSString) {
        var starts = [0]
        let len = ns.length
        var i = 0
        while i < len {
            let c = ns.character(at: i)
            if c == 0x0A { // \n
                starts.append(i + 1)
            } else if c == 0x0D { // \r or \r\n
                if i + 1 < len, ns.character(at: i + 1) == 0x0A { i += 1 }
                starts.append(i + 1)
            }
            i += 1
        }
        lineStarts = starts
        length = len
    }

    public var lineCount: Int { lineStarts.count }

    /// Updates the index after `oldRange` (in the previous text) was replaced
    /// by `insertedLength` characters, rescanning only around the edit.
    /// `text` is the full text after the edit. Cost is O(edit + lines moved),
    /// so typing in a huge file does not rescan the document.
    public mutating func apply(replacing oldRange: NSRange, insertedLength: Int, in text: NSString) {
        let oldLen = length
        let newLen = text.length
        let delta = insertedLength - oldRange.length
        let a = max(0, oldRange.location - 1)
        let oldHi = min(oldLen, NSMaxRange(oldRange) + 1)
        let newHi = min(newLen, oldRange.location + insertedLength + 1)
        // First start > a, first start > oldHi.
        let lo = firstIndex(greaterThan: a)
        let hi = firstIndex(greaterThan: oldHi)
        var fresh: [Int] = []
        var i = a
        while i < newHi {
            let c = text.character(at: i)
            if c == 0x0A {
                fresh.append(i + 1)
            } else if c == 0x0D {
                if !(i + 1 < newLen && text.character(at: i + 1) == 0x0A) { fresh.append(i + 1) }
            }
            i += 1
        }
        fresh.removeAll { $0 <= a || $0 > newHi }
        var tail = Array(lineStarts[hi...])
        for k in tail.indices { tail[k] += delta }
        lineStarts.replaceSubrange(lo..., with: fresh + tail)
        length = newLen
    }

    private func firstIndex(greaterThan x: Int) -> Int {
        var lo = 0, hi = lineStarts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= x { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// 1-based line number containing `offset` (clamped to the document).
    public func lineNumber(at offset: Int) -> Int {
        let o = max(0, min(offset, length))
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= o { lo = mid } else { hi = mid - 1 }
        }
        return lo + 1
    }

    /// Range of 1-based `line`, including its line terminator. Nil when out of range.
    public func range(ofLine line: Int) -> NSRange? {
        guard line >= 1, line <= lineStarts.count else { return nil }
        let start = lineStarts[line - 1]
        let end = line < lineStarts.count ? lineStarts[line] : length
        return NSRange(location: start, length: end - start)
    }

    /// 1-based column of `offset` within its line.
    public func column(at offset: Int) -> Int {
        let line = lineNumber(at: offset)
        return max(0, min(offset, length)) - lineStarts[line - 1] + 1
    }
}

public enum LineEnding: String, Sendable {
    case lf = "\n", crlf = "\r\n", cr = "\r"

    /// The dominant line ending of `text`, defaulting to LF.
    public static func detect(_ text: String) -> LineEnding {
        var lf = 0, crlf = 0, cr = 0
        var prevCR = false
        for u in text.utf16 {
            if u == 0x0A {
                if prevCR { crlf += 1; cr -= 1 } else { lf += 1 }
                prevCR = false
            } else if u == 0x0D {
                cr += 1; prevCR = true
            } else { prevCR = false }
        }
        if crlf > lf && crlf >= cr { return .crlf }
        if cr > lf { return .cr }
        return .lf
    }
}

/// Plain-text search used by the agent tools and the editor.
public enum TextSearch {
    /// All non-overlapping occurrences of `needle` in `haystack`, as UTF-16 ranges.
    public static func ranges(of needle: String, in haystack: String, caseSensitive: Bool = true) -> [NSRange] {
        guard !needle.isEmpty else { return [] }
        let ns = haystack as NSString
        var result: [NSRange] = []
        var searchRange = NSRange(location: 0, length: ns.length)
        let options: NSString.CompareOptions = caseSensitive ? [.literal] : [.literal, .caseInsensitive]
        while searchRange.length > 0 {
            let r = ns.range(of: needle, options: options, range: searchRange)
            if r.location == NSNotFound { break }
            result.append(r)
            let next = r.location + max(r.length, 1)
            searchRange = NSRange(location: next, length: ns.length - next)
        }
        return result
    }

    /// Heuristic used to skip binary files: a NUL byte in the first 8 KB.
    public static func looksBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }
}

/// Leading whitespace of the line containing `offset`, for auto-indent.
public func leadingIndentation(ofLineAt offset: Int, in text: String) -> String {
    let index = LineIndex(text)
    guard let range = index.range(ofLine: index.lineNumber(at: offset)) else { return "" }
    let line = (text as NSString).substring(with: range)
    return String(line.prefix { $0 == " " || $0 == "\t" })
}
