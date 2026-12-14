import Foundation
import XCTest
import BurinCore
@testable import BurinApp

@MainActor
final class HarnSessionUsagePresentationTests: XCTestCase {
    private func metadata(_ usage: String) throws -> HarnSessionMetadata {
        let json = #"{"schema":"harn.run_view.v1","schema_version":1,"usage":\#(usage)}"#
        let view = try JSONDecoder().decode(HarnRunView.self, from: Data(json.utf8))
        return HarnSessionInspector.metadata(from: view, persistedPath: "/fixture")
    }

    func testCompleteCostDoesNotRequireLegacyTotalCost() throws {
        let value = try metadata(#"{"cost_usd":0.12,"known_cost_usd":0.12,"call_count":1}"#)
        XCTAssertTrue(value.usageDetailText?.contains("$0.12") == true)
    }

    func testKnownSubtotalOwnsThePartialCostDisplay() throws {
        let value = try metadata(#"{"total_cost":0.01,"cost_usd":null,"known_cost_usd":0.05,"unpriced_calls":1,"call_count":2}"#)
        XCTAssertTrue(value.usageDetailText?.contains("$0.05") == true)
        XCTAssertTrue(value.usageDetailText?.contains("at least") == true)
        XCTAssertFalse(value.usageDetailText?.contains("$0.01") == true)
    }

    func testReportedZeroIsVisible() throws {
        let value = try metadata(#"{"cost_usd":0,"known_cost_usd":0,"call_count":1}"#)
        XCTAssertTrue(value.usageDetailText?.contains("$0.0000") == true)
    }

    func testEmptyProjectionDoesNotBecomeAReportedZero() throws {
        let value = try metadata(#"{"total_cost":0,"cost_usd":null,"known_cost_usd":0,"call_count":0}"#)
        XCTAssertNil(value.usageDetailText)
    }
}
