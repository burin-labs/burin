import XCTest
@testable import BurinApp
@testable import BurinCore

@MainActor
final class ModelPickerAvailabilityTests: XCTestCase {
    func testGroqIsTypedAndPresentInBundledCatalogProjection() {
        XCTAssertEqual(LLMProviderType.fromRegistryName("groq"), .groq)
        let models = ProviderRegistry.shared.llmModels()
        XCTAssertTrue(
            models.contains {
                $0.provider == .groq && $0.name.localizedCaseInsensitiveContains("GPT-OSS")
            },
            "Groq GPT-OSS must appear in IDE catalog projection"
        )
    }

    func testSearchFindsGroqOssAcrossSynonymsWithASavedKey() {
        let groqModels = ProviderRegistry.shared.llmModels().filter { $0.provider == .groq }
        XCTAssertFalse(groqModels.isEmpty)

        let rows = ModelPickerBrowseBuilder.rows(
            from: groqModels,
            isDirectlyConfigured: { $0 == .groq }
        )
        XCTAssertTrue(rows.allSatisfy { $0.availability == .configuredHosted })

        for query in ["groq", "gpt oss", "120b", "byok"] {
            let matches = rows.filter { ModelPickerBrowseBuilder.matches($0, query: query) }
            XCTAssertFalse(matches.isEmpty, "query \(query) should find a Groq row")
            XCTAssertTrue(
                matches.contains {
                    $0.model.id.contains("gpt-oss-120b") || $0.model.name.contains("120B")
                },
                "query \(query) should include GPT-OSS 120B"
            )
        }
    }

    func testKeyReadinessDistinguishesSavedFromMissingKey() {
        let models = [
            LLMModel(
                id: "groq/openai/gpt-oss-120b",
                name: "GPT-OSS 120B (Groq)",
                displayName: "GPT-OSS 120B",
                provider: .groq,
                capabilities: Set(),
                contextWindow: 131_072
            ),
            LLMModel(
                id: "claude-sonnet-4-6",
                name: "Claude Sonnet 4.6",
                displayName: "Sonnet 4.6",
                provider: .anthropic,
                capabilities: Set(),
                contextWindow: 200_000
            )
        ]
        let rows = ModelPickerBrowseBuilder.rows(
            from: models,
            isDirectlyConfigured: { $0 == .anthropic }
        )
        let groq = rows.first { $0.model.provider == .groq }
        let anthropic = rows.first { $0.model.provider == .anthropic }
        XCTAssertEqual(groq?.availability, .unavailable)
        XCTAssertEqual(anthropic?.availability, .configuredHosted)
        // The chip states key readiness, not the supply mechanism: "direct key"
        // could be read as either "needs one" or "has one".
        XCTAssertEqual(groq?.availability.badgeLabel, "needs key")
        XCTAssertEqual(anthropic?.availability.badgeLabel, "key saved")
        XCTAssertNil(anthropic?.requirement, "a saved key leaves nothing to fix")
        XCTAssertTrue(groq?.isReady == false)
    }

    func testEmptyLocalOnlyAndUnavailableFixtures() {
        let empty = ModelPickerBrowseBuilder.rows(
            from: [],
            isDirectlyConfigured: { _ in false }
        )
        XCTAssertTrue(empty.isEmpty)

        let localOnly = ModelPickerBrowseBuilder.rows(
            from: [
                LLMModel(
                    id: "devstral-small-2:24b",
                    name: "Devstral Small 2 24B",
                    provider: .ollama,
                    capabilities: Set<ModelCapability>(),
                    contextWindow: 8_000
                )
            ],
            isDirectlyConfigured: { $0 == .ollama }
        )
        XCTAssertEqual(localOnly.first?.availability, .localInstalled)

        let unavailable = ModelPickerBrowseBuilder.rows(
            from: [
                LLMModel(
                    id: "groq/openai/gpt-oss-120b",
                    name: "GPT-OSS 120B (Groq)",
                    provider: .groq,
                    capabilities: Set<ModelCapability>(),
                    contextWindow: 131_072
                )
            ],
            isDirectlyConfigured: { _ in false }
        )
        XCTAssertEqual(unavailable.first?.availability, .unavailable)
        // The environment-variable spelling stays available for diagnostics...
        XCTAssertEqual(unavailable.first?.unavailableReason, "needs GROQ_API_KEY")
        // ...while the pane shows what to do about it, in product words.
        XCTAssertEqual(
            unavailable.first?.requirement,
            "Add your Groq API key below to use this model."
        )
        XCTAssertEqual(unavailable.first?.isReady, false)
    }
}
