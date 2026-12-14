import XCTest
@testable import BurinCore

final class InlineCompletionResultTests: XCTestCase {
    private func fixture() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/inline-completion-reported.json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func decode(_ value: [String: Any]) throws -> InlineCompletionResult {
        let data = try JSONSerialization.data(withJSONObject: value)
        return try InlineCompletionResult.decode(XCTUnwrap(String(data: data, encoding: .utf8)))
    }

    func testDecodesActualCompletionReceiptWithoutRepricing() throws {
        let result = try decode(fixture())
        XCTAssertEqual(result.text, "return 42;")
        XCTAssertEqual(result.provider, "openai")
        XCTAssertEqual(result.model, "gpt-4o-mini")
        XCTAssertEqual(result.usage.inputTokens, 1000)
        XCTAssertEqual(result.usage.outputTokens, 4)
        XCTAssertEqual(result.usage.cacheReadTokens, 100)
        XCTAssertEqual(result.usage.completeCostUSD, 0.0001449)
        XCTAssertEqual(result.usage.knownCostUSD, 0.0001449)
    }

    func testPartialUsagePreservesSubtotalButRefusesCompleteAmount() throws {
        var value = try fixture()
        var usage = try XCTUnwrap(value["usage"] as? [String: Any])
        usage["unpriced_calls"] = 1
        usage["accounting_status"] = "partial"
        value["usage"] = usage
        let result = try decode(value)
        XCTAssertNil(result.usage.completeCostUSD)
        XCTAssertEqual(result.usage.knownCostUSD, 0.0001449)

        usage["cost_usd"] = NSNull()
        usage["usage_unknown_calls"] = 1
        usage["accounting_status"] = "unknown"
        value["usage"] = usage
        XCTAssertNil(try decode(value).usage.completeCostUSD)
    }

    func testMissingCallCensusDoesNotBecomeMeasuredZero() throws {
        var value = try fixture()
        var usage = try XCTUnwrap(value["usage"] as? [String: Any])
        usage.removeValue(forKey: "provider_call_count")
        value["usage"] = usage
        XCTAssertNil(try decode(value).usage.completeCostUSD)
        XCTAssertEqual(InlineCompletionUsage.noInference.completeCostUSD, 0)
    }

    func testRejectsOldTextAndMalformedAccounting() throws {
        XCTAssertThrowsError(try InlineCompletionResult.decode("return 42;"))
        var value = try fixture()
        var usage = try XCTUnwrap(value["usage"] as? [String: Any])
        usage["input_tokens"] = -1
        value["usage"] = usage
        XCTAssertThrowsError(try decode(value))
        usage["input_tokens"] = Int.max
        usage["output_tokens"] = Int.max
        value["usage"] = usage
        XCTAssertThrowsError(try decode(value))
        usage.removeValue(forKey: "known_cost_usd")
        value["usage"] = usage
        XCTAssertThrowsError(try decode(value))
    }
}
