import XCTest
@testable import BurinApp

/// Tests for BurinSpacing design-system constants.
final class BurinSpacingTests: XCTestCase {

    func testValuesAscending() {
        XCTAssertLessThan(BurinSpacing.xxs, BurinSpacing.xs)
        XCTAssertLessThan(BurinSpacing.xs, BurinSpacing.sm)
        XCTAssertLessThan(BurinSpacing.sm, BurinSpacing.md)
        XCTAssertLessThan(BurinSpacing.md, BurinSpacing.lg)
        XCTAssertLessThan(BurinSpacing.lg, BurinSpacing.xl)
        XCTAssertLessThan(BurinSpacing.xl, BurinSpacing.xxl)
    }

    func testExpectedValues() {
        XCTAssertEqual(BurinSpacing.xxs, 2)
        XCTAssertEqual(BurinSpacing.xs, 4)
        XCTAssertEqual(BurinSpacing.sm, 8)
        XCTAssertEqual(BurinSpacing.md, 12)
        XCTAssertEqual(BurinSpacing.lg, 16)
        XCTAssertEqual(BurinSpacing.xl, 24)
        XCTAssertEqual(BurinSpacing.xxl, 32)
    }
}
