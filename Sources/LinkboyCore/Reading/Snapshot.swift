import Foundation

/// A reading list that never drops or reorders an item: items read since it was taken stay put so you can step
/// back to them, and new arrivals join at the top.
public struct Snapshot: Sendable {
    public let scope: ListScope
    public private(set) var ids: [Int64]
    /// Index into `ids` of the item being read; nil before the first `next()`.
    public var cursor: Int?

    public static func take(_ scope: ListScope, store: Store) throws -> Snapshot {
        Snapshot(scope: scope, ids: try store.entryIDs(matching: scope), cursor: nil)
    }

    /// Moves forward and returns that item's id; nil (cursor unchanged) at the end or for an empty list.
    public mutating func next() -> Int64? {
        let target = (cursor ?? -1) + 1
        guard ids.indices.contains(target) else { return nil }
        cursor = target
        return ids[target]
    }

    /// Moves back and returns that item's id; nil (cursor unchanged) at the start or before the first `next()`.
    public mutating func previous() -> Int64? {
        guard let cursor, cursor > 0 else { return nil }
        self.cursor = cursor - 1
        return ids[cursor - 1]
    }

    /// The next `depth` ids after `id` in list order; empty at the end, for an unknown id or a depth below 1.
    public func prefetchTargets(after id: Int64, depth: Int) -> [Int64] {
        guard depth > 0, let index = ids.firstIndex(of: id) else { return [] }
        return Array(ids.dropFirst(index + 1).prefix(depth))
    }

    /// Puts the ids not already listed above the list, in the order given, keeping the cursor on its item. Returns
    /// the ids that joined.
    public mutating func join(_ incoming: [Int64]) -> [Int64] {
        let known = Set(ids)
        var joined: [Int64] = []
        for id in incoming where !known.contains(id) && !joined.contains(id) { joined.append(id) }
        ids.insert(contentsOf: joined, at: 0)
        if let cursor { self.cursor = cursor + joined.count }
        return joined
    }
}
