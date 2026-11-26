import Foundation
import GitKit

/// Where a diff hunk shows up in the editor of the *new* file: which lines
/// were added, and where removed lines used to be ("ghost" lines drawn in a
/// gap before an anchor line, since they are no longer in the buffer).
public struct ChangeMarks: Sendable, Equatable {
    public struct Ghost: Sendable, Equatable {
        /// 1-based line of the new file the removed lines appear above;
        /// one past the last line when they were at the end of the file.
        public var anchorLine: Int
        public var lines: [String]
        public init(anchorLine: Int, lines: [String]) { self.anchorLine = anchorLine; self.lines = lines }
    }

    /// 1-based line numbers in the new file.
    public var addedLines: [Int]
    public var ghosts: [Ghost]

    public init(addedLines: [Int], ghosts: [Ghost]) { self.addedLines = addedLines; self.ghosts = ghosts }

    /// The first new-file line the change touches (for navigation and the hunk's buttons).
    public var firstLine: Int {
        min(addedLines.first ?? .max, ghosts.first?.anchorLine ?? .max)
    }

    public init(hunk: Hunk) {
        var added: [Int] = []
        var ghosts: [Ghost] = []
        var removed: [String] = []
        // The new-file line before the hunk's first line (for a pure deletion,
        // newStart is the line the removal comes after).
        var lastNew = hunk.newCount == 0 ? hunk.newStart : hunk.newStart - 1
        func flush(anchor: Int) {
            if !removed.isEmpty { ghosts.append(Ghost(anchorLine: anchor, lines: removed)); removed = [] }
        }
        for line in hunk.lines {
            switch line.kind {
            case .removed:
                removed.append(line.text)
            case .added, .context:
                let n = line.newLine ?? lastNew + 1
                flush(anchor: n)
                if line.kind == .added { added.append(n) }
                lastNew = n
            case .noNewline:
                break
            }
        }
        flush(anchor: lastNew + 1)
        self.init(addedLines: added, ghosts: ghosts)
    }
}
