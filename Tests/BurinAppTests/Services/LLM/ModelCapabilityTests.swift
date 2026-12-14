import XCTest
@testable import BurinApp
import BurinCore

final class ModelCapabilityTests: XCTestCase {

    func testCapabilitiesSet() {
        let model = LLMModel(
            id: "test",
            name: "Test",
            provider: .anthropic,
            capabilities: [.tools, .vision, .streaming]
        )
        XCTAssertTrue(model.supports(.tools))
        XCTAssertTrue(model.supports(.vision))
        XCTAssertTrue(model.supports(.streaming))
        XCTAssertFalse(model.supports(.extendedThinking))
        XCTAssertFalse(model.supports(.promptCaching))
    }

    func testBackwardsCompatInit() {
        let model = LLMModel(
            id: "test",
            name: "Test",
            provider: .openai,
            supportsTools: true,
            supportsVision: false
        )
        XCTAssertTrue(model.supportsTools)
        XCTAssertFalse(model.supportsVision)
        XCTAssertTrue(model.capabilities.contains(.tools))
        XCTAssertFalse(model.capabilities.contains(.vision))
    }

    func testModelHashing() {
        let m1 = LLMModel(id: "id1", name: "A", provider: .anthropic, capabilities: [])
        let m2 = LLMModel(id: "id1", name: "B", provider: .openai, capabilities: [.tools])
        let m3 = LLMModel(id: "id2", name: "C", provider: .ollama, capabilities: [])
        let set: Set<LLMModel> = [m1, m2, m3]
        XCTAssertEqual(set.count, 3)
    }

    func testAllCapabilityRawValues() {
        // Ensure raw values match what's in models.json
        XCTAssertEqual(ModelCapability.tools.rawValue, "tools")
        XCTAssertEqual(ModelCapability.vision.rawValue, "vision")
        XCTAssertEqual(ModelCapability.extendedThinking.rawValue, "extended_thinking")
        XCTAssertEqual(ModelCapability.streaming.rawValue, "streaming")
        XCTAssertEqual(ModelCapability.promptCaching.rawValue, "prompt_caching")
    }

    func testContextWindowDefaults() {
        let anthropic = LLMModel(id: "test", name: "T", provider: .anthropic, supportsTools: true)
        let openai = LLMModel(id: "test2", name: "T", provider: .openai, supportsTools: true)
        let ollama = LLMModel(id: "test3", name: "T", provider: .ollama, supportsTools: true)

        XCTAssertGreaterThan(anthropic.contextWindow, 100_000)
        XCTAssertGreaterThan(openai.contextWindow, 100_000)
        XCTAssertGreaterThan(ollama.contextWindow, 0)
        XCTAssertLessThanOrEqual(ollama.contextWindow, 32_000)
    }

    func testVercelAIGatewayProviderIdentityRoundTrips() {
        XCTAssertEqual(LLMProviderType.vercelAIGateway.harnName, "vercel_ai_gateway")
        XCTAssertEqual(
            LLMProviderType.fromRegistryName("vercel_ai_gateway"),
            .vercelAIGateway
        )
        XCTAssertEqual(
            LLMProviderInfo(
                providerName: "Vercel AI Gateway",
                modelId: "openai/gpt-5.4-nano"
            ).harnProviderName,
            "vercel_ai_gateway"
        )
    }
}
