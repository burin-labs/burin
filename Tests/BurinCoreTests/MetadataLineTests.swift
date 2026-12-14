import XCTest

@testable import BurinCore

final class MetadataLineTests: XCTestCase {
    func testJoinsWithCommasAndSkipsAbsentParts() {
        XCTAssertEqual(MetadataLine.join(["1,740 in", nil, "", "130 out"]), "1,740 in, 130 out")
        XCTAssertEqual(["a", " ", "b"].metadataJoined(), "a, b")
        XCTAssertEqual([String]().metadataJoined(), "")
    }

    func testCountsAgreeWithTheirNoun() {
        XCTAssertEqual(MetadataLine.count(1, "tool call"), "1 tool call")
        XCTAssertEqual(MetadataLine.count(0, "tool call"), "0 tool calls")
        XCTAssertEqual(MetadataLine.count(2, "match", plural: "matches"), "2 matches")
    }
}
