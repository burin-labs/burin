import XCTest
@testable import BurinCore

final class ProviderRegistryReasoningTests: XCTestCase {
    func testBundledReasoningProjectsSonnet55AndSol61Contracts() throws {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        XCTAssertEqual(registry.alias(named: "sonnet5")?.modelID, "claude-sonnet-5")
        for (provider, id) in [
            ("anthropic", "claude-sonnet-5-5"),
            ("openrouter", "anthropic/claude-sonnet-5.5")
        ] {
            let entry = try XCTUnwrap(registry.modelEntry(id: id, provider: provider))
            XCTAssertTrue(entry.capabilities.contains("adaptive_thinking"), id)
            XCTAssertFalse(entry.capabilities.contains("extended_thinking"), id)
        }
        let entry = try XCTUnwrap(registry.modelEntry(id: "gpt-6.1-sol", provider: "openai"))
        XCTAssertFalse(entry.capabilities.contains("adaptive_thinking"))
        XCTAssertFalse(entry.reasoningEffortLevels.contains("none"))
        XCTAssertTrue(entry.reasoningEffortLevels.contains("low"))
    }
}
