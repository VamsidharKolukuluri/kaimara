import Foundation
import GitKit

/// Per-hunk accept/reject of a turn's edits.
///
/// Edits are already in the working tree. *Accept* keeps a hunk (it just
/// leaves the pending list); *Reject* reverse-applies that hunk to the
/// working tree. Hunks are identified by content, so rejecting one does not
/// disturb the identity of the others.
public struct ReviewController: Sendable {
    public let store: CheckpointStore
    public init(store: CheckpointStore) { self.store = store }

    /// Current diffs for the review, with accepted hunks filtered out.
    public func pending(_ review: TurnReview, accepted: Set<String>) throws -> [FileDiff] {
        try store.diffSince(review.checkpoint).compactMap { file in
            var f = file
            f.hunks = file.hunks.filter { !accepted.contains(Self.key(file.path, $0)) }
            return (f.hunks.isEmpty && !f.isBinary) ? nil : f
        }
    }

    public static func key(_ path: String, _ hunk: Hunk) -> String { path + "#" + hunk.id }

    public func reject(_ hunk: Hunk, in file: FileDiff) throws {
        try store.git.discard(hunk: hunk, of: file)
    }

    /// Restores one file to its checkpoint state (also handles binary files
    /// and files the agent created or deleted).
    public func rejectFile(_ path: String, review: TurnReview) throws {
        let url = store.git.root.appendingPathComponent(path)
        if let data = store.contents(of: path, in: review.checkpoint) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
