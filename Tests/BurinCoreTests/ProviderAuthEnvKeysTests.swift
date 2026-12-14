import XCTest
@testable import BurinCore

/// Coverage for provider-scoped auth metadata. Session callers use this
/// catalog-owned mapping to declare only the providers they intend Harn to use.
final class ProviderAuthEnvKeysTests: XCTestCase {

    private func makeRegistry() -> ProviderRegistry {
        let toml = """
        [providers.anthropic]
        base_url = "https://api.anthropic.com/v1"
        auth_style = "header"
        auth_header = "x-api-key"
        auth_env = "ANTHROPIC_API_KEY"

        [providers.huggingface]
        base_url = "https://router.huggingface.co/v1"
        auth_style = "bearer"
        auth_env = ["HF_TOKEN", "HUGGINGFACE_API_KEY"]

        [providers.ollama]
        base_url = "http://localhost:11434"
        auth_style = "none"
        """
        return ProviderRegistry(tomlContent: toml)
    }

    func testAuthEnvironmentKeysStayOwnedByEachProvider() {
        let registry = makeRegistry()

        XCTAssertEqual(registry.provider(named: "anthropic")?.authEnvKeys, ["ANTHROPIC_API_KEY"])
        XCTAssertEqual(
            registry.provider(named: "huggingface")?.authEnvKeys,
            ["HF_TOKEN", "HUGGINGFACE_API_KEY"]
        )
        XCTAssertEqual(registry.provider(named: "ollama")?.authEnvKeys, [])
    }

    func testBundledCatalogRetainsNonTypedProviderAuthMetadata() {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        let nonTypedProviders = ["cerebras", "groq", "deepseek", "mistral"]
        let keys = Set(nonTypedProviders.flatMap {
            registry.provider(named: $0)?.authEnvKeys ?? []
        })

        XCTAssertFalse(keys.isEmpty)
        XCTAssertTrue(keys.allSatisfy { $0.hasSuffix("_API_KEY") })
    }
}
