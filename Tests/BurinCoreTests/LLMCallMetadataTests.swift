@testable import BurinCore
import XCTest

final class LLMCallMetadataTests: XCTestCase {

    func testParseCompleteTelemetry() {
        let sessionId = UUID()
        let body: [String: Any] = [
            "model": "claude-opus-4-6",
            "provider": "anthropic",
            "phase": "repair",
            "prompt_tokens": 4200,
            "completion_tokens": 150,
            "cost_usd": 0.0315,
            "first_token_ms": 220,
            "total_ms": 1850,
            "tool_calls": [
                ["name": "read_file", "ms": 12],
                ["name": "search", "ms": 18]
            ]
        ]
        guard let metadata = LLMCallMetadata.parse(dapTelemetry: body, sessionId: sessionId) else {
            return XCTFail("Expected successful parse")
        }
        XCTAssertEqual(metadata.sessionId, sessionId)
        XCTAssertEqual(metadata.model, "claude-opus-4-6")
        XCTAssertEqual(metadata.provider, "anthropic")
        XCTAssertEqual(metadata.phase, "repair")
        XCTAssertEqual(metadata.promptTokens, 4200)
        XCTAssertEqual(metadata.completionTokens, 150)
        XCTAssertEqual(metadata.costUSD, 0.0315)
        XCTAssertEqual(metadata.firstTokenLatencyMs, 220)
        XCTAssertEqual(metadata.totalLatencyMs, 1850)
        XCTAssertEqual(metadata.toolCallCount, 2)
        XCTAssertEqual(metadata.toolCallMs, 30)
    }

    func testParseInfersProviderViaSharedHelperWhenProviderAbsent() {
        // With no explicit `provider`, the display label is inferred through the
        // single shared ProviderRegistry helper (same source of truth as
        // routing), so telemetry labels cannot drift from provider resolution.
        let cases: [(model: String, provider: String)] = [
            ("claude-opus-4-6", "anthropic"),
            ("gpt-4o", "openai"),
            ("local:qwen3", "local"),
            ("ollama:llama3", "ollama"),
            ("BigScience/bloom", "huggingface"),
            ("vendor/model", "openrouter"),
            ("mystery-model", "—")
        ]
        for testCase in cases {
            let body: [String: Any] = ["model": testCase.model]
            guard let metadata = LLMCallMetadata.parse(dapTelemetry: body, sessionId: UUID()) else {
                return XCTFail("Expected parse for \(testCase.model)")
            }
            XCTAssertEqual(
                metadata.provider, testCase.provider,
                "inferred provider for \(testCase.model)"
            )
            XCTAssertEqual(
                ProviderRegistry.inferProviderFromModelID(testCase.model) ?? "—",
                testCase.provider,
                "shared helper must agree for \(testCase.model)"
            )
        }
    }

    func testParseRejectsMissingRequiredFields() {
        let sessionId = UUID()
        let body: [String: Any] = ["prompt_tokens": 100]  // no model / provider
        XCTAssertNil(LLMCallMetadata.parse(dapTelemetry: body, sessionId: sessionId))
    }

    func testParseAcceptsMinimalFields() {
        let sessionId = UUID()
        let body: [String: Any] = ["model": "m", "provider": "p"]
        guard let metadata = LLMCallMetadata.parse(dapTelemetry: body, sessionId: sessionId) else {
            return XCTFail("Expected parse with minimal required fields")
        }
        XCTAssertEqual(metadata.model, "m")
        XCTAssertEqual(metadata.provider, "p")
        XCTAssertNil(metadata.phase)
        XCTAssertNil(metadata.promptTokens)
        XCTAssertEqual(metadata.toolCallCount, 0)
    }
}
