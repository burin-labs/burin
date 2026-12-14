import XCTest
@testable import BurinCore

final class CostCalculatorTests: XCTestCase {
    func testFormatsSettledAmountsAndTokenCounts() {
        XCTAssertEqual(CostCalculator.formatCost(0), "$0.00")
        XCTAssertEqual(CostCalculator.formatCost(0.001), "$0.0010")
        XCTAssertEqual(CostCalculator.formatCost(1.5), "$1.50")
        XCTAssertEqual(CostCalculator.formatTokenCount(500), "500")
        XCTAssertEqual(CostCalculator.formatTokenCount(1500), "1.5K")
        XCTAssertEqual(CostCalculator.formatTokenCount(1_500_000), "1.5M")
    }
}
