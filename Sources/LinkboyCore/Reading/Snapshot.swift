import Foundation

/// A reading list: entry ids in list order, newest first. Moving forward skips items the scope no longer admits
/// (in Unread, those already read); moving back steps through every item still listed. Only `refresh` changes
/// which items are listed, and it never reorders them.
public struct Snapshot: Sendable {
    public let scope: ListScope
    public private(set) var ids: [Int64]
    /// Index into `ids` of the item being read; nil before the first `next(admitted:)`.
    public var cursor: Int?

    public static func take(_ scope: ListScope, store: Store) throws -> Snapshot {
        Snapshot(scope: scope, ids: try store.entryIDs(matching: scope), cursor: nil)
    }

    /// Moves to the first item after the cursor that `admitted` holds and returns its id; nil (cursor unchanged)
    /// when there is none.
    public mutating func next(admitted: Set<Int64>) -> Int64? {
        guard let target = ids.indices.dropFirst((cursor ?? -1) + 1).first(where: { admitted.contains(ids[$0]) })
        else { return nil }
        cursor = target
        return ids[target]
    }

    /// Moves back one item, read or not, and returns its id; nil (cursor unchanged) at the start or before the
    /// first `next(admitted:)`.
    public mutating func previous() -> Int64? {
        guard let cursor, cursor > 0 else { return nil }
        self.cursor = cursor - 1
        return ids[cursor - 1]
    }

    /// The next `depth` ids after `id` that `admitted` holds, in list order: what `next(admitted:)` would reach.
    /// Empty at the end, for an unknown id or a depth below 1.
    public func prefetchTargets(after id: Int64, depth: Int, admitted: Set<Int64>) -> [Int64] {
        guard depth > 0, let index = ids.firstIndex(of: id) else { return [] }
        return Array(ids.dropFirst(index + 1).filter(admitted.contains).prefix(depth))
    }

    /// Drops the items neither `admitted` nor `keeping` holds, and puts `arrivals` that `admitted` lists and the
    /// list doesn't above the rest, in `admitted`'s order. `admitted` is the scope's ids in list order. The cursor
    /// stays on its item, or is cleared if that item left.
    public mutating func refresh(admitted: [Int64], arrivals: Set<Int64>, keeping: Set<Int64>) {
        let held = cursor.map { ids[$0] }
        let admits = Set(admitted)
        let listed = Set(ids)
        let joined = admitted.filter { arrivals.contains($0) && !listed.contains($0) }
        ids = joined + ids.filter { admits.contains($0) || keeping.contains($0) }
        cursor = held.flatMap { ids.firstIndex(of: $0) }
    }
}
