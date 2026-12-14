//
//  ComposerUsageFooterTests.swift
//  BurinAppTests
//
//  The line under the composer used to show total tokens, current context, and
//  "N% full" on every turn, wrapping onto two lines in a narrow panel. By
//  default it now shows only context fullness, and only once it matters.
//

import XCTest
@testable import BurinApp

final class ComposerUsageFooterTests: XCTestCase {
    private func footer(
        showsDetails: Bool = false,
        fraction: Double,
        contextTokens: Int? = 19_200,
        totalTokens: Int = 108_700,
        usageDetail: String? = "4 calls",
        cost: String? = nil
    ) -> ComposerUsageFooter {
        ComposerUsageFooter(
            showsDetails: showsDetails,
            contextFraction: fraction,
            contextTokens: contextTokens,
            contextWindow: 1_050_000,
            totalTokens: totalTokens,
            usageDetail: usageDetail,
            cost: cost
        )
    }

    func testDefaultFooterIsEmptyUntilContextIsHalfFull() {
        let early = footer(fraction: 0.018)
        XCTAssertNil(early.detailText)
        XCTAssertNil(early.fullnessText)

        let justUnder = footer(fraction: 0.499)
        XCTAssertNil(justUnder.fullnessText)

        let half = footer(fraction: 0.5)
        XCTAssertTrue(half.fullnessText?.contains("50%") == true)
        XCTAssertNil(half.detailText, "token totals stay opt-in")
    }

    func testDetailsShowOneLineOfTotalsAndAlwaysShowFullness() {
        let usage = footer(showsDetails: true, fraction: 0.018, cost: "$0.12")
        XCTAssertTrue(usage.detailText?.contains("108.7K") == true)
        XCTAssertTrue(usage.detailText?.contains("4 calls") == true)
        XCTAssertTrue(usage.detailText?.contains("$0.12") == true)
        XCTAssertTrue(usage.fullnessText?.contains("1%") == true)
        XCTAssertTrue(usage.fullnessHelp?.contains("19.2K") == true)
        XCTAssertTrue(usage.fullnessHelp?.contains("1.1M") == true)
    }

    func testNoContextReadingShowsNoFullness() {
        XCTAssertNil(footer(showsDetails: true, fraction: 0.9, contextTokens: nil).fullnessText)
        XCTAssertNil(
            footer(showsDetails: true, fraction: 0, totalTokens: 0, usageDetail: nil).detailText,
            "an empty details line must not render a lone separator"
        )
    }
}
