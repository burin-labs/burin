import XCTest
@testable import CollaborationEngine

final class IdentifierTests: XCTestCase {
    func testOpIdOrdersByCounterThenSite() {
        let id = OpId(counter: 1, site: "a")
        XCTAssertTrue(id < OpId(counter: 2, site: "a"))
        XCTAssertTrue(id < OpId(counter: 1, site: "b"), "Same counter, 'a' < 'b'")
        XCTAssertEqual(OpId(counter: 42, site: "abc").stringKey, "42@abc")
    }

    func testLamportClockTicksAndKeepsTheLargerCounter() {
        var clock = LamportClock(4)
        XCTAssertEqual(clock.tick(), 5)
        clock.merge(remote: 3)
        XCTAssertEqual(clock.counter, 5, "Max should keep local")
        clock.merge(remote: 10)
        XCTAssertEqual(clock.counter, 10, "Max should take remote")
    }
}
