import XCTest
@testable import LinkboyCore

final class SnapshotTests: XCTestCase {
    private var dir: URL!
    private let all: Set<Int64> = [1, 2, 3]

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkboy-snapshot-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore() throws -> Store { try Store(path: dir.appendingPathComponent("linkboy.sqlite")) }

    private func entry(_ id: Int64, status: EntryStatus = .unread, published: TimeInterval) -> Entry {
        Entry(id: id, feedID: 1, status: status, title: "T\(id)", url: URL(string: "https://example.com/\(id)")!,
              commentsURL: nil, publishedAt: Date(timeIntervalSince1970: published),
              changedAt: Date(timeIntervalSince1970: published), starred: false,
              feed: FeedRef(id: 1, title: "Feed", category: CategoryRef(id: 10, title: "Tech")))
    }

    /// Ids 3, 2, 1 in list order (newest first).
    private func seeded() throws -> Store {
        let store = try makeStore()
        try store.upsert([entry(1, published: 100), entry(2, published: 200), entry(3, published: 300)])
        return store
    }

    private func taken() throws -> Snapshot { try Snapshot.take(.unread(category: nil, feed: nil), store: seeded()) }

    func testTakeStartsWithoutCursor() throws {
        let snap = try taken()
        XCTAssertEqual(snap.ids, [3, 2, 1])
        XCTAssertNil(snap.cursor)
    }

    func testNextAndPreviousClampAtEnds() throws {
        var snap = try taken()
        XCTAssertNil(snap.previous())
        XCTAssertEqual(snap.next(admitted: all), 3)
        XCTAssertNil(snap.previous())
        XCTAssertEqual(snap.cursor, 0)
        XCTAssertEqual(snap.next(admitted: all), 2)
        XCTAssertEqual(snap.next(admitted: all), 1)
        XCTAssertNil(snap.next(admitted: all))
        XCTAssertEqual(snap.cursor, 2)
        XCTAssertEqual(snap.previous(), 2)
    }

    func testNextOnEmptySnapshotIsNil() throws {
        var snap = try Snapshot.take(.starred, store: seeded())
        XCTAssertNil(snap.next(admitted: all))
        XCTAssertNil(snap.cursor)
    }

    func testNextSkipsItemsTheScopeNoLongerAdmits() throws {
        var snap = try taken()
        XCTAssertEqual(snap.next(admitted: [3, 1]), 3)
        XCTAssertEqual(snap.next(admitted: [1]), 1, "next landed on an item already read")
        XCTAssertNil(snap.next(admitted: []))
        XCTAssertEqual(snap.cursor, 2)
    }

    func testPreviousStepsBackOntoReadItems() throws {
        var snap = try taken()
        XCTAssertEqual(snap.next(admitted: all), 3)
        XCTAssertEqual(snap.next(admitted: [2, 1]), 2)
        XCTAssertEqual(snap.previous(), 3, "previous skipped the item just read")
    }

    func testPrefetchTargetsAreWhatNextReaches() throws {
        let snap = try taken()
        XCTAssertEqual(snap.prefetchTargets(after: 3, depth: 1, admitted: all), [2])
        XCTAssertEqual(snap.prefetchTargets(after: 3, depth: 1, admitted: [1]), [1])
        XCTAssertEqual(snap.prefetchTargets(after: 3, depth: 2, admitted: all), [2, 1])
        XCTAssertEqual(snap.prefetchTargets(after: 2, depth: 5, admitted: all), [1])
        XCTAssertEqual(snap.prefetchTargets(after: 3, depth: 0, admitted: all), [])
        XCTAssertEqual(snap.prefetchTargets(after: 1, depth: 1, admitted: all), [])
        XCTAssertEqual(snap.prefetchTargets(after: 99, depth: 1, admitted: all), [])
    }

    func testRefreshDropsReadItemsButKeepsTheOnesAsked() throws {
        var snap = try taken()
        XCTAssertEqual(snap.next(admitted: all), 3)
        XCTAssertEqual(snap.next(admitted: all), 2)
        // 3 and 2 read; 2 is open, 3 was open before it.
        snap.refresh(admitted: [1], arrivals: [], keeping: [2])
        XCTAssertEqual(snap.ids, [2, 1])
        XCTAssertEqual(snap.cursor, 0)
    }

    func testRefreshJoinsArrivalsAtTheTopInListOrder() throws {
        var snap = try taken()
        XCTAssertEqual(snap.next(admitted: all), 3)
        snap.refresh(admitted: [9, 8, 3, 2, 1, 7], arrivals: [7, 8, 9, 3], keeping: [])
        XCTAssertEqual(snap.ids, [9, 8, 7, 3, 2, 1])
        XCTAssertEqual(snap.cursor, 3)
    }

    func testRefreshNeverJoinsAnArrivalTheScopeRejects() throws {
        var snap = try taken()
        snap.refresh(admitted: [3, 2, 1], arrivals: [9], keeping: [])
        XCTAssertEqual(snap.ids, [3, 2, 1])
        XCTAssertNil(snap.cursor)
    }

    func testRefreshClearsTheCursorWhenItsItemLeaves() throws {
        var snap = try taken()
        XCTAssertEqual(snap.next(admitted: all), 3)
        snap.refresh(admitted: [2, 1], arrivals: [], keeping: [])
        XCTAssertEqual(snap.ids, [2, 1])
        XCTAssertNil(snap.cursor)
        XCTAssertEqual(snap.next(admitted: [2, 1]), 2)
    }
}
