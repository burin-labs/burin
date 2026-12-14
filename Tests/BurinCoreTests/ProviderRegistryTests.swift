import XCTest
@testable import BurinCore

final class ProviderRegistryTests: XCTestCase {

    private func makeRegistry() -> ProviderRegistry {
        let toml = """
        [providers.anthropic]
        base_url = "https://api.anthropic.com/v1"
        auth_style = "header"
        auth_header = "x-api-key"
        auth_env = "ANTHROPIC_API_KEY"
        features = ["prompt_caching", "thinking"]

        [providers.anthropic.extra_headers]
        anthropic-version = "2023-06-01"

        [providers.anthropic.healthcheck]
        method = "POST"
        path = "/messages/count_tokens"
        body = '{"model":"claude-sonnet-4-6","messages":[{"role":"user","content":"x"}]}'

        [providers.huggingface]
        base_url = "https://router.huggingface.co/v1"
        auth_style = "bearer"
        auth_env = ["HF_TOKEN", "HUGGINGFACE_API_KEY"]

        [providers.ollama]
        base_url = "http://localhost:11434"
        auth_style = "none"

        [aliases]
        sonnet = { id = "claude-sonnet-4-6", provider = "anthropic" }
        haiku = { id = "claude-haiku-4-5-20251001", provider = "anthropic" }
        deepseek = { id = "deepseek-ai/DeepSeek-V3-0324", provider = "huggingface", tool_format = "native" }
        "local-gemma4" = { id = "gemma4:26b", provider = "ollama", tool_format = "native" }
        """
        return ProviderRegistry(tomlContent: toml)
    }

    func testProvidersDecoded() {
        let registry = makeRegistry()
        let providers = registry.providers()
        XCTAssertEqual(providers.count, 3)
        XCTAssertEqual(registry.provider(named: "anthropic")?.authHeader, "x-api-key")
        XCTAssertEqual(registry.provider(named: "anthropic")?.authEnvKeys, ["ANTHROPIC_API_KEY"])
        XCTAssertEqual(registry.provider(named: "anthropic")?.extraHeaders["anthropic-version"], "2023-06-01")
        XCTAssertEqual(registry.provider(named: "anthropic")?.healthcheck?.method, "POST")
        XCTAssertEqual(registry.provider(named: "anthropic")?.healthcheck?.path, "/messages/count_tokens")
        XCTAssertEqual(
            registry.provider(named: "huggingface")?.authEnvKeys,
            ["HF_TOKEN", "HUGGINGFACE_API_KEY"]
        )
        XCTAssertFalse(registry.provider(named: "ollama")?.requiresAPIKey ?? true)
    }

    func testAliasLookupCaseInsensitive() {
        let registry = makeRegistry()
        XCTAssertEqual(registry.alias(named: "SONNET")?.modelID, "claude-sonnet-4-6")
        XCTAssertEqual(registry.alias(named: "local-gemma4")?.provider, "ollama")
        XCTAssertEqual(registry.alias(named: "deepseek")?.toolFormat, "native")
    }

    func testResolveAlias() {
        let registry = makeRegistry()
        let resolved = registry.resolve(modelID: "sonnet")
        XCTAssertEqual(resolved?.modelID, "claude-sonnet-4-6")
        XCTAssertEqual(resolved?.provider, "anthropic")
        XCTAssertEqual(resolved?.alias, "sonnet")
    }

    func testResolveRawModelIDViaInferenceRules() {
        let registry = makeRegistry()

        XCTAssertEqual(registry.resolve(modelID: "claude-opus-4-7")?.provider, "anthropic")
        XCTAssertEqual(registry.resolve(modelID: "gpt-4o")?.provider, "openai")
        XCTAssertEqual(registry.resolve(modelID: "o3-mini")?.provider, "openai")
        XCTAssertEqual(registry.resolve(modelID: "Qwen/Qwen3-Coder-Next")?.provider, "huggingface")
        XCTAssertEqual(registry.resolve(modelID: "deepseek/deepseek-v3.2")?.provider, "openrouter")
        XCTAssertEqual(registry.resolve(modelID: "or-gemini-flash")?.provider, "openrouter")
        XCTAssertEqual(registry.resolve(modelID: "gemma4:26b")?.provider, "ollama")
    }

    func testResolveUnknownReturnsNil() {
        let registry = makeRegistry()
        XCTAssertNil(registry.resolve(modelID: "not-a-real-model"))
    }

    func testHasAPIKey() {
        let registry = makeRegistry()
        let envWithAnthropic = ["ANTHROPIC_API_KEY": "sk-ant-abc"]
        XCTAssertTrue(registry.hasAPIKey(for: "anthropic", env: envWithAnthropic))
        XCTAssertFalse(registry.hasAPIKey(for: "huggingface", env: envWithAnthropic))
        XCTAssertTrue(registry.hasAPIKey(for: "ollama", env: [:]))

        let envHF = ["HUGGINGFACE_API_KEY": "hf_xyz"]
        XCTAssertTrue(registry.hasAPIKey(for: "huggingface", env: envHF))
    }

    func testReleasedSDKCredentialInputsProjectWithoutAnAPIKeyRequirement() throws {
        let data = try XCTUnwrap(ProviderRegistry.bundledCatalogData())
        let catalog = try JSONDecoder().decode(HarnProviderCatalog.self, from: data)
        let sdkProviders = catalog.providers.filter { !($0.auth.credentialEnv ?? []).isEmpty }
        XCTAssertFalse(sdkProviders.isEmpty, "Reach the released SDK credential contract")
        let registry = ProviderRegistry.bundledCatalogRegistry()
        for declared in sdkProviders {
            let provider = try XCTUnwrap(registry.provider(named: declared.id))
            XCTAssertEqual(provider.credentialEnvKeys, declared.auth.credentialEnv ?? [])
            XCTAssertEqual(
                provider.credentialEnvironmentKeys,
                Set(declared.auth.env).union(declared.auth.credentialEnv ?? [])
            )
            XCTAssertEqual(provider.requiresAPIKey, declared.auth.required && !declared.auth.env.isEmpty)
            XCTAssertEqual(provider.authRequired, declared.auth.required)
        }
    }

    func testNovelSDKInputsAreNotAPIKeyAlternatives() throws {
        let registry = ProviderRegistry(tomlContent: """
        [providers.fixture_sdk]
        auth_style = "fixture_sdk"
        credential_env = ["FIXTURE_SDK_TOKEN", "FIXTURE_SDK_PROFILE"]

        [providers.fixture_mixed]
        auth_style = "bearer"
        auth_env = ["FIXTURE_API_PRIMARY", "FIXTURE_API_SECONDARY"]
        credential_env = ["FIXTURE_SDK_TOKEN"]
        """)
        let sdk = try XCTUnwrap(registry.provider(named: "fixture_sdk"))
        XCTAssertTrue(sdk.authRequired)
        XCTAssertFalse(sdk.requiresAPIKey)
        XCTAssertEqual(sdk.credentialEnvKeys, ["FIXTURE_SDK_TOKEN", "FIXTURE_SDK_PROFILE"])
        XCTAssertEqual(sdk.credentialEnvironmentKeys, ["FIXTURE_SDK_TOKEN", "FIXTURE_SDK_PROFILE"])
        XCTAssertFalse(registry.hasAPIKey(for: "fixture_mixed", env: ["FIXTURE_SDK_TOKEN": "fixture-sdk-input"]))
        XCTAssertTrue(registry.hasAPIKey(for: "fixture_mixed", env: ["FIXTURE_API_SECONDARY": "fixture-api-key"]))
    }

    func testKnownModelNames() {
        let registry = makeRegistry()
        let names = registry.knownModelNames()
        XCTAssertEqual(names, ["deepseek", "haiku", "local-gemma4", "sonnet"])
    }

    func testMalformedTomlFallsBackToEmpty() {
        let broken = ProviderRegistry(tomlContent: "this is = not valid =\n[[unclosed")
        XCTAssertTrue(broken.providers().isEmpty)
        XCTAssertTrue(broken.aliases().isEmpty)
        XCTAssertTrue(broken.modelCatalog().isEmpty)
    }

    func testProviderDisplayMetadata() {
        let toml = """
        [providers.anthropic]
        display_name = "Anthropic"
        icon = "brain.head.profile"
        auth_style = "header"
        auth_env = "ANTHROPIC_API_KEY"
        """
        let registry = ProviderRegistry(tomlContent: toml)
        let provider = registry.provider(named: "anthropic")
        XCTAssertEqual(provider?.displayName, "Anthropic")
        XCTAssertEqual(provider?.icon, "brain.head.profile")
    }

    func testModelCatalogDecoding() {
        let toml = """
        [providers.anthropic]
        display_name = "Anthropic"
        icon = "brain.head.profile"

        [models]
        "claude-sonnet-4-6" = { name = "Claude Sonnet 4.6", provider = "anthropic", context_window = 200000, capabilities = ["tools", "vision", "streaming", "prompt_caching"], availability = "serverless", family = "anthropic-claude", lineage = "claude-sonnet-opus", tier = "frontier", strengths = ["coding", "tool_use"] }
        "gemma4:26b" = { name = "Gemma 4 26B MoE", provider = "ollama", context_window = 131072, runtime_context_window = 32768, stream_timeout = 300, capabilities = ["tools", "vision", "streaming"] }
        """
        let registry = ProviderRegistry(tomlContent: toml)
        let entries = registry.modelCatalog()
        XCTAssertEqual(entries.count, 2)

        let sonnet = registry.modelEntry(id: "claude-sonnet-4-6")
        XCTAssertEqual(sonnet?.name, "Claude Sonnet 4.6")
        XCTAssertEqual(sonnet?.provider, "anthropic")
        XCTAssertEqual(sonnet?.contextWindow, 200000)
        XCTAssertNil(sonnet?.streamTimeout)
        XCTAssertTrue(sonnet?.capabilities.contains("prompt_caching") ?? false)
        XCTAssertEqual(sonnet?.availability, "serverless")
        XCTAssertEqual(sonnet?.family, "anthropic-claude")
        XCTAssertEqual(sonnet?.lineage, "claude-sonnet-opus")
        XCTAssertEqual(sonnet?.tier, "frontier")
        XCTAssertTrue(sonnet?.strengths.contains("coding") ?? false)

        let gemma = registry.modelEntry(id: "gemma4:26b")
        XCTAssertEqual(gemma?.streamTimeout, 300)
        XCTAssertEqual(gemma?.contextWindow, 131072)
        XCTAssertEqual(gemma?.runtimeContextWindow, 32768)
        XCTAssertEqual(gemma?.effectiveContextWindow, 32768)
    }

    func testLLMModelConstructionFromCatalog() {
        let toml = """
        [providers.anthropic]
        display_name = "Anthropic"

        [models]
        "claude-sonnet-4-6" = { name = "Claude Sonnet 4.6", provider = "anthropic", context_window = 200000, runtime_context_window = 65536, capabilities = ["tools", "vision", "thinking"] }
        """
        let registry = ProviderRegistry(tomlContent: toml)
        let models = registry.llmModels()
        XCTAssertEqual(models.count, 1)
        let sonnet = models[0]
        XCTAssertEqual(sonnet.id, "claude-sonnet-4-6")
        XCTAssertEqual(sonnet.provider, .anthropic)
        XCTAssertTrue(sonnet.supportsTools)
        XCTAssertTrue(sonnet.supportsVision)
        XCTAssertTrue(sonnet.supportsThinking)
        XCTAssertEqual(sonnet.contextWindow, 200000)
        XCTAssertEqual(sonnet.runtimeContextWindow, 65536)
        XCTAssertEqual(sonnet.effectiveContextWindow, 65536)
    }

    func testThinkingEnabledByDefaultPrefersCatalogCapabilities() {
        let toml = """
        [providers.ollama]
        display_name = "Ollama"
        auth_style = "none"

        [aliases]
        "local-gemma4" = { id = "gemma4:26b", provider = "ollama", tool_format = "native" }

        [models]
        "gemma4:26b" = { name = "Gemma 4 26B", provider = "ollama", context_window = 131072, capabilities = ["tools", "thinking"] }
        """
        let registry = ProviderRegistry(tomlContent: toml)
        XCTAssertTrue(registry.thinkingEnabledByDefault(modelID: "local-gemma4"))
        XCTAssertTrue(registry.thinkingEnabledByDefault(modelID: "gemma4:26b"))
    }

    func testThinkingEnabledByDefaultDoesNotGuessFromModelName() {
        let registry = makeRegistry()
        XCTAssertFalse(registry.thinkingEnabledByDefault(modelID: "qwen3.6-35b-a3b-ud-q4-k-xl"))
        XCTAssertFalse(registry.thinkingEnabledByDefault(modelID: "gemma-4-26b-a4b-it"))
        XCTAssertFalse(registry.thinkingEnabledByDefault(modelID: "gpt-4o"))
    }

    func testDeprecationMetadataParsesFromOverlay() {
        let toml = """
        [providers.openrouter]
        auth_style = "bearer"
        auth_env = "OPENROUTER_API_KEY"

        [models]
        "legacy/model" = { name = "Legacy", provider = "openrouter", context_window = 4096, deprecation_status = "deprecated", deprecation_note = "Use modern/model", quality_tags = ["legacy"] }
        """
        let registry = ProviderRegistry(tomlContent: toml)
        let model = registry.modelEntry(id: "legacy/model")
        XCTAssertTrue(model?.isDeprecated ?? false)
        XCTAssertEqual(model?.deprecationNote, "Use modern/model")
        XCTAssertEqual(model?.qualityTags, ["legacy"])
    }

    // MARK: - Pricing / Opus 4.7

    func testOpusAliasPointsAtNewestOpus() {
        let registry = ProviderRegistry.shared
        // The bare `opus` alias moves forward with each release, so assert the
        // property rather than the literal id: it names an Opus row, and that
        // row is the highest generation the catalog carries.
        guard let currentID = registry.alias(named: "opus")?.modelID else {
            return XCTFail("the `opus` alias must resolve")
        }
        XCTAssertTrue(currentID.hasPrefix("claude-opus-"), "got \(currentID)")
        let current = ProviderRegistry.claudeGeneration(in: currentID) ?? 0
        for pinned in ["opus5", "opus48", "opus47", "opus46"] {
            guard let pinnedID = registry.alias(named: pinned)?.modelID else { continue }
            XCTAssertLessThanOrEqual(
                ProviderRegistry.claudeGeneration(in: pinnedID) ?? 0, current,
                "`opus` (\(currentID)) must be at least as new as `\(pinned)` (\(pinnedID))")
        }
        // The pinning aliases stay addressable so a pinned workflow keeps working.
        XCTAssertEqual(registry.alias(named: "opus47")?.modelID, "claude-opus-4-7")
        XCTAssertEqual(registry.alias(named: "opus46")?.modelID, "claude-opus-4-6")
    }

    func testBestAnthropicFrontierModelPrefersNewestOpus() {
        let registry = ProviderRegistry.shared
        // Fable 5 is in the catalog but must NOT hijack automatic escalation:
        // it is a separate Mythos-class tier at 2x Opus pricing with
        // safety-classifier refusals. Escalation stays on the newest Opus,
        // which is by definition what the `opus` alias resolves to.
        let best = registry.bestAnthropicFrontierModel()
        XCTAssertEqual(best, registry.alias(named: "opus")?.modelID)
        XCTAssertTrue(best?.hasPrefix("claude-opus-") ?? false, "got \(best ?? "nil")")
    }

    func testClaudeGenerationParsing() {
        XCTAssertEqual(ProviderRegistry.claudeGeneration(in: "claude-opus-5"), 5.0)
        XCTAssertEqual(ProviderRegistry.claudeGeneration(in: "claude-fable-5"), 5.0)
        XCTAssertEqual(ProviderRegistry.claudeGeneration(in: "claude-opus-4-8"), 4.8)
        XCTAssertEqual(ProviderRegistry.claudeGeneration(in: "claude-opus-4-7"), 4.7)
        XCTAssertEqual(ProviderRegistry.claudeGeneration(in: "claude-opus-4-6"), 4.6)
        XCTAssertEqual(ProviderRegistry.claudeGeneration(in: "claude-sonnet-4-6"), 4.6)
        XCTAssertEqual(ProviderRegistry.claudeGeneration(in: "claude-haiku-4-5-20251001"), 4.5)
        XCTAssertNil(ProviderRegistry.claudeGeneration(in: "gpt-4o"))
    }

}

extension ProviderRegistryTests {

    func testFastModePricingUsesExplicitRatesOrScalesEveryStandardRate() {
        let standard = ProviderRegistry.Pricing(
            inputPerMTok: 2, outputPerMTok: 3, cacheReadPerMTok: 5, cacheWritePerMTok: 7
        )
        let expected = ProviderRegistry.Pricing(
            inputPerMTok: 6, outputPerMTok: 9, cacheReadPerMTok: 15, cacheWritePerMTok: 21
        )
        let scaled = ProviderRegistry.FastMode(param: "service_tier", value: "fast", costMultiplier: 3)
        XCTAssertEqual(scaled.effectivePricing(standard: standard), expected)
        XCTAssertEqual(
            scaled.effectivePricing(standard: .init(inputPerMTok: 2, outputPerMTok: 3)),
            .init(inputPerMTok: 6, outputPerMTok: 9)
        )
        let explicit = ProviderRegistry.FastMode(
            param: "service_tier", value: "fast", pricing: standard, costMultiplier: 3
        )
        XCTAssertEqual(explicit.effectivePricing(standard: expected), standard)
        XCTAssertEqual(explicit.effectivePricing(standard: nil), standard)
        XCTAssertNil(scaled.effectivePricing(standard: nil))
        XCTAssertNil(ProviderRegistry.FastMode(param: "service_tier", value: "fast").effectivePricing(standard: standard))
    }

    /// Every catalog pricing field is either scaled into a derived fast price or
    /// named here as left to Harn's settlement. A repin that grows
    /// `HarnModelPricing` fails this test until the new field is classified.
    func testCatalogPricingFieldDisposition() {
        let scaled: Set<String> = [
            "inputPerMTok", "outputPerMTok", "cacheReadPerMTok", "cacheWritePerMTok", "cacheWrite1hPerMTok"
        ]
        let settledByHarn: Set<String> = [
            "inputTokenBands", "promotions", "schedules", "hostedToolFees", "modalityRates"
        ]
        let probe = ProviderRegistry.Pricing(
            cacheReadPerMTok: 1, cacheWrite1hPerMTok: 1, cacheWritePerMTok: 1,
            hostedToolFees: nil, inputPerMTok: 1, inputTokenBands: nil, modalityRates: nil,
            outputPerMTok: 1, promotions: nil, schedules: nil
        )
        let fields = Set(Mirror(reflecting: probe).children.compactMap(\.label))
        XCTAssertEqual(fields, scaled.union(settledByHarn))
        XCTAssertTrue(scaled.isDisjoint(with: settledByHarn))

        let fast = ProviderRegistry.FastMode(param: "service_tier", value: "fast", costMultiplier: 2)
        XCTAssertEqual(fast.effectivePricing(standard: probe)?.cacheWrite1hPerMTok, 2)
    }

    func testOpenAITierAliasesFollowTheirCatalogRole() throws {
        let registry = ProviderRegistry.shared
        // The tier aliases follow the newest generation a catalog refresh
        // names, so hold them to their role rather than to one model.
        for tier in ["frontier", "mid", "small"] {
            let target = try XCTUnwrap(registry.alias(named: "openai/\(tier)")?.modelID, tier)
            let entry = try XCTUnwrap(registry.modelEntry(id: target), target)
            XCTAssertEqual(entry.provider, "openai", target)
            XCTAssertEqual(entry.tier, tier, target)
        }
        XCTAssertEqual(
            registry.qcDefaultModel(provider: "openai"),
            registry.alias(named: "openai/small")?.modelID
        )
    }

    func testProviderOverlayParsesAndResolvesRegionalEndpointMetadata() throws {
        let registry = ProviderRegistry(tomlContent: """
        [providers.fixture]
        display_name = "Fixture"
        base_url = "https://global.example.test/v1"
        base_url_env = "FIXTURE_BASE_URL"
        region_env = "FIXTURE_REGION"
        auth_style = "none"

        [providers.fixture.regions.eu]
        base_url = "https://eu.example.test/v1"
        label = "EU"
        source_url = "https://docs.example.test/regions"
        last_verified = "2026-07-09"
        notes = "Regional endpoint"
        """)

        let provider = try XCTUnwrap(registry.provider(named: "fixture"))
        XCTAssertEqual(provider.regionEnvKey, "FIXTURE_REGION")
        XCTAssertEqual(provider.regions["eu"]?.baseURL, "https://eu.example.test/v1")
        XCTAssertEqual(provider.regions["eu"]?.label, "EU")
        XCTAssertEqual(provider.regions["eu"]?.sourceURL, "https://docs.example.test/regions")
        XCTAssertEqual(provider.regions["eu"]?.lastVerified, "2026-07-09")
        XCTAssertEqual(provider.regions["eu"]?.notes, "Regional endpoint")
        XCTAssertEqual(
            provider.resolvedBaseURL(environment: ["FIXTURE_REGION": "EU"]),
            "https://eu.example.test/v1"
        )
        XCTAssertEqual(
            provider.resolvedBaseURL(environment: ["FIXTURE_REGION": "missing"]),
            "https://global.example.test/v1"
        )
        XCTAssertEqual(
            provider.resolvedBaseURL(
                environment: [
                    "FIXTURE_BASE_URL": "https://proxy.example.test/v1",
                    "FIXTURE_REGION": "eu"
                ]
            ),
            "https://proxy.example.test/v1"
        )
    }

    /// This proves the Swift boundary carries observations to Rust and projects
    /// the result. Selection and normalization vectors live with the Rust owner.
    func testRustDefaultProjectionPreservesObservedInventoryAndRoute() async throws {
        typealias Inventory = ProviderRegistry.LocalModelInventory
        let registry = ProviderRegistry.bundledCatalogRegistry()
        let local = try XCTUnwrap(registry.resolve(modelID: "local"))
        let qcDefault = try XCTUnwrap(registry.qcDefaultModel(provider: local.provider))
        XCTAssertNotEqual(local.modelID, qcDefault, "fixture needs the variant and qc default to differ")
        let unknown = try await registry.defaultModel(for: .local)
        XCTAssertEqual(unknown, local)
        let inventory = Inventory([local.provider: [qcDefault]])
        let installedOnly = try await registry.defaultModel(
            for: .local,
            localInventory: inventory
        )
        XCTAssertEqual(installedOnly?.modelID, qcDefault)
        XCTAssertEqual(installedOnly?.provider, local.provider)
        let membership = try await registry.contains(provider: local.provider, modelID: qcDefault, localInventory: inventory)
        let unmeasured = try await registry.contains(provider: local.provider, modelID: qcDefault, localInventory: .unknown)
        let absent = try await registry.contains(provider: local.provider, modelID: qcDefault, localInventory: Inventory([local.provider: []]))
        XCTAssertEqual(membership, true)
        XCTAssertNil(unmeasured)
        XCTAssertEqual(absent, false)
    }

    func testCatalogVariantsResolveAsSelectors() {
        let registry = ProviderRegistry.bundledCatalogRegistry()

        let balanced = registry.resolve(modelID: "balanced")
        let balancedVariant = registry.variant(named: "balanced")
        XCTAssertEqual(balanced?.modelID, balancedVariant?.modelID)
        XCTAssertEqual(balanced?.provider, balancedVariant?.provider)
        XCTAssertEqual(balanced?.alias, "balanced")
        XCTAssertEqual(balanced?.toolFormat, balancedVariant.flatMap {
            registry.modelEntry(id: $0.modelID, provider: $0.provider)?.toolPreferredFormat
        })

        let localVariant = registry.variant(named: "local")
        let local = registry.resolve(modelID: "local")
        let localModel = localVariant.flatMap {
            registry.modelEntry(id: $0.modelID, provider: $0.provider)
        }
        XCTAssertEqual(local?.modelID, localVariant?.modelID)
        XCTAssertEqual(local?.provider, localVariant?.provider)
        XCTAssertEqual(local?.alias, "local")
        XCTAssertEqual(local?.toolFormat, localModel?.toolPreferredFormat)
    }

    func testTextOnlyModelWithoutPreferredFormatFallsBackToJSONLikeRustCatalog() {
        let registry = ProviderRegistry(tomlContent: """
        [providers.fixture]
        display_name = "Fixture"
        auth_style = "none"

        [models."fixture-text"]
        name = "Fixture Text"
        provider = "fixture"
        context_window = 8192

        [models."fixture-text".tool_support]
        native = false
        text = true

        [aliases]
        fixture-text = { id = "fixture-text", provider = "fixture" }
        """)

        let resolved = registry.resolve(modelID: "fixture-text")

        XCTAssertEqual(resolved?.toolFormat, "json")
    }

    /// The bundled catalog's OpenAI family, found by what it is rather than by
    /// an id a catalog refresh renames.
    private func bundledOpenAIFamily(_ registry: ProviderRegistry) throws -> ProviderRegistry.ModelFamily {
        try XCTUnwrap(registry.modelFamilies().first { $0.provider == "openai" })
    }

    private func familyDimension(
        _ family: ProviderRegistry.ModelFamily,
        kind: String
    ) throws -> HarnModelFamilyDimension {
        try XCTUnwrap(family.dimensions.first { $0.kind == kind }, kind)
    }

    func testBundledCatalogProjectsOrderedModelFamilyGrid() throws {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        let family = try bundledOpenAIFamily(registry)

        XCTAssertEqual(family.dimensions.map(\.key), ["variant", "effort"])
        XCTAssertEqual(family.dimensions.map(\.kind), ["model", "reasoning_effort"])
        XCTAssertEqual(family.presets.map(\.id), ["fast", "balanced", "deep"])

        let cells = registry.modelFamilyCells(familyID: family.id)
        XCTAssertEqual(cells.count, family.dimensions.reduce(1) { $0 * $1.orderedValues.count })
        XCTAssertGreaterThan(cells.count, 1)
        XCTAssertTrue(cells.allSatisfy(\.isEnabled))
        func corner(_ pick: ([HarnModelFamilyValue]) -> HarnModelFamilyValue?) -> [String: String] {
            Dictionary(uniqueKeysWithValues: family.dimensions.compactMap { dimension in
                pick(dimension.orderedValues).map { (dimension.key, $0.value) }
            })
        }
        XCTAssertEqual(cells.first?.coordinates, corner(\.first))
        XCTAssertEqual(cells.last?.coordinates, corner(\.last))
    }

    func testBundledCatalogResolvesFamilyPresetWithoutEncodingModelNames() throws {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        let family = try bundledOpenAIFamily(registry)
        let deep = try XCTUnwrap(family.presets.first { $0.id == "deep" })
        let variants = try familyDimension(family, kind: "model")
        let efforts = try familyDimension(family, kind: "reasoning_effort")
        let variant = try XCTUnwrap(variants.orderedValues.first { $0.value == deep.coordinates[variants.key] })

        XCTAssertEqual(registry.modelFamilyPresets().map(\.id), ["fast", "balanced", "deep"])

        let selection = try XCTUnwrap(registry.modelFamilySelection(
            familyID: family.id,
            coordinates: deep.coordinates
        ))

        XCTAssertEqual(selection.provider, "openai")
        XCTAssertEqual(selection.modelID, variant.modelID)
        XCTAssertEqual(selection.reasoningEffort, deep.coordinates[efforts.key])
        let entry = try XCTUnwrap(registry.modelEntry(id: selection.modelID))
        XCTAssertTrue(entry.reasoningEffortLevels.contains(selection.reasoningEffort ?? ""))
        XCTAssertFalse(entry.blurb?.isEmpty ?? true)
    }

    func testModelFamilyRejectsUnknownOrIncompleteCoordinates() throws {
        let registry = ProviderRegistry.bundledCatalogRegistry()
        let family = try bundledOpenAIFamily(registry)
        let variants = try familyDimension(family, kind: "model")
        let efforts = try familyDimension(family, kind: "reasoning_effort")
        let variant = try XCTUnwrap(variants.orderedValues.first).value
        let effort = try XCTUnwrap(efforts.orderedValues.first).value

        XCTAssertNotNil(
            registry.modelFamilySelection(
                familyID: family.id,
                coordinates: [variants.key: variant, efforts.key: effort]
            )
        )
        XCTAssertNil(
            registry.modelFamilySelection(
                familyID: family.id,
                coordinates: [variants.key: variant]
            )
        )
        XCTAssertNil(
            registry.modelFamilySelection(
                familyID: family.id,
                coordinates: [variants.key: "unknown", efforts.key: effort]
            )
        )
    }

}
