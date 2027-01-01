import XCTest

@testable import BurinCore

final class MetadataLineTests: XCTestCase {
    func testJoinsWithCommasAndSkipsEmptyParts() {
        XCTAssertEqual(["a", "", " ", "b"].metadataJoined(), "a, b")
        XCTAssertEqual([String]().metadataJoined(), "")
    }
}
