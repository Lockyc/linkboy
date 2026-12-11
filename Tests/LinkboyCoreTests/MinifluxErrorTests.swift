import XCTest
@testable import LinkboyCore

final class MinifluxErrorTests: XCTestCase {
    /// A disabled Categories item names the real cause, never "offline" for a server that answered.
    func testUnavailableNamesTheCause() {
        XCTAssertEqual(MinifluxError.transport("timed out").unavailable("Categories"), "Categories unavailable offline")
        XCTAssertEqual(MinifluxError.unauthorized.unavailable("Categories"), "Miniflux rejected the API key")
        XCTAssertEqual(MinifluxError.http(500).unavailable("Categories"),
                       "Categories unavailable: Miniflux answered HTTP 500")
        XCTAssertEqual(MinifluxError.decoding("bad").unavailable("Categories"),
                       "Categories unavailable: Miniflux's answer couldn't be read")
    }
}
