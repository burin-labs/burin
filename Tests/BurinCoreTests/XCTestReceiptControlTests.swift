import Foundation
import XCTest
import XCTestReceipts

final class XCTestReceiptControlTests: XCTestCase, XCTestExecutionEvidenceProviding {
    var executionEvidence: [String: String] = [:]

    func testPassingControl() {
        XCTAssertTrue(true)
    }

    func testSkippingControl() throws {
        if ProcessInfo.processInfo.environment["BURIN_XCTEST_CONTROL"] == "1" {
            executionEvidence = ["schema": "burin.xctest-control.v1", "reached": "true"]
            throw XCTSkip("Deliberate execution-receipt negative control")
        }
    }
}
