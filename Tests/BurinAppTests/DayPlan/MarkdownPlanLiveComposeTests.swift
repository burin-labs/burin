import Foundation
import XCTest
@testable import BurinApp

final class MarkdownPlanLiveComposeTests: XCTestCase {
    func testFencedAndBarePlannerResponsesDecodeIdentically() throws {
        let json = "{\"objective\": \"ship\"}"
        for raw in [json, "```json \(json)```", "```\(json)```", "```json\n\(json)\n```"] {
            let stripped = MarkdownPlanLiveCompose.stripCodeFences(raw)
            XCTAssertEqual(stripped, json)
            let object = try JSONSerialization.jsonObject(with: Data(stripped.utf8)) as? [String: String]
            XCTAssertEqual(object?["objective"], "ship")
        }
    }
}
