import Foundation
import XCTest
@testable import BurinCore

final class ProviderRegistryRefreshTests: XCTestCase {
    private var minimalCatalogJSON: Data {
        get throws { try currentCatalogFixture(rawMinimalCatalogJSON) }
    }

    override func tearDown() {
        ProviderRegistry.shared.resetToBundledCatalog()
        super.tearDown()
    }

    func testRefreshRetainsCatalogPricingBandsAndDataControlScope() throws {
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: minimalCatalogJSON) as? [String: Any])
        var models = try XCTUnwrap(payload["models"] as? [[String: Any]])
        models[0]["pricing"] = [
            "input_per_mtok": 2.0, "output_per_mtok": 8.0,
            "input_token_bands": [["minimum_input_tokens": 100_000, "input_multiplier": 2, "output_multiplier": 1.5]],
            "promotions": [[
                "id": "launch", "starts_on": "2026-09-01", "source_url": "https://example.test/pricing",
                "input_per_mtok": 1.0, "output_per_mtok": 4.0
            ]]
        ]
        var providers = try XCTUnwrap(payload["providers"] as? [[String: Any]])
        providers[0]["data_controls"] = [
            "control_scope": "per_request", "retention_default": "retained",
            "training_default": "does_not_train", "checked_on": "2026-09-01",
            "sources": ["https://example.test/privacy"]
        ]
        payload["models"] = models
        payload["providers"] = providers
        let registry = ProviderRegistry(tomlContent: "")
        try registry.refresh(catalogJSON: JSONSerialization.data(withJSONObject: payload))

        let pricing = try XCTUnwrap(registry.pricing(for: "runtime-model"))
        XCTAssertEqual(pricing.inputTokenBands?.first?.minimumInputTokens, 100_000)
        XCTAssertEqual(pricing.inputTokenBands?.first?.outputMultiplier, 1.5)
        XCTAssertEqual(pricing.promotions?.first?.id, "launch")
        XCTAssertEqual(pricing.promotions?.first?.inputPerMTok, 1)
        XCTAssertEqual(registry.provider(named: "runtime")?.dataHandling?.controlScope, "per_request")
    }

    func testCustomOverlayPreservesFractionalServingLatency() throws {
        let registry = ProviderRegistry(tomlContent: """
        [providers.custom]
        auth_style = "none"
        [providers.custom.performance]
        observed_ttft_ms = 12.5
        [models.custom]
        name = "Custom"
        provider = "custom"
        context_window = 8192
        [models.custom.performance]
        observed_ttft_ms = 25.75
        """)
        XCTAssertEqual(registry.provider(named: "custom")?.performance?.observedTTFTMs, 12.5)
        XCTAssertEqual(registry.modelEntry(id: "custom")?.performance?.observedTTFTMs, 25.75)
    }

    func testRefreshUsesEffectiveRuntimeCatalogWithoutReapplyingHostOverlay() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-refresh-\(UUID().uuidString)", isDirectory: true)
        let overlay = directory.appendingPathComponent("providers.toml")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let oldConfig = getenv("HARN_PROVIDERS_CONFIG").map { String(cString: $0) }
        setenv("HARN_PROVIDERS_CONFIG", overlay.path, 1)
        addTeardownBlock {
            if let oldConfig {
                setenv("HARN_PROVIDERS_CONFIG", oldConfig, 1)
            } else {
                unsetenv("HARN_PROVIDERS_CONFIG")
            }
        }

        try """
        [providers.overlay]
        display_name = "Overlay"
        base_url = "https://overlay.example.test/v1"
        auth_style = "none"
        chat_endpoint = "/chat/completions"

        [aliases]
        overlay-model = { id = "overlay-model", provider = "overlay" }

        [models]
        overlay-model = { name = "Overlay Model", provider = "overlay", context_window = 4096 }

        [qc_defaults]
        overlay = "overlay-model"
        """.write(to: overlay, atomically: true, encoding: .utf8)

        let registry = ProviderRegistry(tomlContent: """
        [aliases]
        stale = { id = "stale-model", provider = "stale" }
        """)

        try registry.refresh(catalogJSON: minimalCatalogJSON)

        XCTAssertNil(registry.alias(named: "stale"))
        XCTAssertEqual(registry.provider(named: "runtime")?.displayName, "Runtime")
        XCTAssertEqual(registry.resolve(modelID: "runtime-model")?.provider, "runtime")
        XCTAssertNil(registry.provider(named: "overlay"))
        XCTAssertNil(registry.resolve(modelID: "overlay-model"))
        XCTAssertNil(registry.qcDefaultModel(provider: "overlay"))
        XCTAssertNotNil(registry.defaultSelectionIdentity)
    }

    /// Every Harn start sends the list, and each announcement makes the app
    /// choose its model again.
    func testOnlyAChangedCatalogIsAnnounced() throws {
        let registry = ProviderRegistry(tomlContent: "")
        var announced = 0
        let observer = NotificationCenter.default.addObserver(
            forName: ProviderRegistry.catalogDidChange, object: registry, queue: nil
        ) { _ in announced += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        try registry.refresh(catalogJSON: runtimeCatalogJSON(gemmaCapabilityTags: ["tools"]))
        let first = try XCTUnwrap(registry.defaultSelectionIdentity)
        try registry.refresh(catalogJSON: runtimeCatalogJSON(gemmaCapabilityTags: ["tools"]))
        XCTAssertEqual(announced, 1)
        XCTAssertEqual(registry.defaultSelectionIdentity, first, "a turn would choose its model again")

        try registry.refresh(catalogJSON: runtimeCatalogJSON(gemmaCapabilityTags: ["tools", "streaming"]))
        XCTAssertEqual(announced, 2)
        XCTAssertEqual(registry.modelEntry(id: "google/gemma-4-e4b-it")?.capabilities.contains("streaming"), true)

        registry.resetToBundledCatalog()
        try registry.refresh(catalogJSON: runtimeCatalogJSON(gemmaCapabilityTags: ["tools", "streaming"]))
        XCTAssertEqual(announced, 3, "the bundled list had taken its place")
    }

    /// Documented contract + regression guard for the vendored-vs-runtime catalog
    /// skew. `refresh()` is AUTHORITATIVE: it wholesale-replaces storage with the
    /// Harn *runtime* catalog (`HarnVMBridge.refreshProviderRegistryFromRuntime`
    /// calls it on every pipeline `start()`). Burin does NOT keep a parallel richer
    /// "overlay" catalog — Harn owns the catalog/capability contract (AGENTS.md).
    /// The vendored bundled catalog may be a (possibly stale) superset; code needing
    /// its contents must read `ProviderRegistry.bundledCatalogRegistry()`, which a
    /// runtime refresh of any one registry instance never mutates.
    ///
    /// Pins the fix for the bug where a pipeline run silently replaced Gemma 4's
    /// Harn-owned `streaming` capability in the process-wide `.shared`, poisoning
    /// catalog-content tests under a non-parallel run.
    func testRuntimeRefreshIsAuthoritativeBundledRegistryRetainsVendoredCaps() throws {
        // Precondition: the vendored bundled catalog ships Harn's streaming fact.
        let bundled = ProviderRegistry.bundledCatalogRegistry()
        XCTAssertTrue(
            bundled.modelEntry(id: "google/gemma-4-e4b-it")?.capabilities.contains("streaming") ?? false,
            "precondition: vendored catalog ships gemma-4 with streaming"
        )

        // Refresh with a runtime catalog whose gemma-4 lacks the vendored streaming tag
        // (mirrors what the pinned harn binary's runtime emits).
        try bundled.refresh(catalogJSON: runtimeCatalogJSON(gemmaCapabilityTags: ["tools"]))

        // refresh() is authoritative — the registry now reflects the runtime catalog;
        // it does NOT merge prior bundled facts back in.
        let refreshedCaps = bundled.modelEntry(id: "google/gemma-4-e4b-it")?.capabilities ?? []
        XCTAssertFalse(
            refreshedCaps.contains("streaming"),
            "refresh() replaces storage with the runtime catalog; it must not resurrect the bundled streaming tag"
        )
        XCTAssertTrue(
            refreshedCaps.contains("tools"),
            "refresh() applied the runtime catalog's capabilities"
        )

        // bundledCatalogRegistry() is the stable accessor for vendored facts: a fresh
        // instance is unaffected by the refresh above.
        XCTAssertTrue(
            ProviderRegistry.bundledCatalogRegistry()
                .modelEntry(id: "google/gemma-4-e4b-it")?.capabilities.contains("streaming") ?? false,
            "bundledCatalogRegistry() always reflects the vendored catalog, regardless of runtime refreshes"
        )
    }

    func testSharedRegistryResetRestoresBundledCatalogAfterRuntimeRefresh() throws {
        XCTAssertTrue(
            ProviderRegistry.shared
                .modelEntry(id: "google/gemma-4-e4b-it")?.capabilities.contains("streaming") ?? false,
            "precondition: shared starts from the vendored bundled catalog"
        )

        try ProviderRegistry.shared.refresh(catalogJSON: runtimeCatalogJSON(gemmaCapabilityTags: ["tools"]))
        XCTAssertFalse(
            ProviderRegistry.shared
                .modelEntry(id: "google/gemma-4-e4b-it")?.capabilities.contains("streaming") ?? false,
            "runtime refresh should be authoritative until the test resets shared state"
        )

        ProviderRegistry.shared.resetToBundledCatalog()
        XCTAssertTrue(
            ProviderRegistry.shared
                .modelEntry(id: "google/gemma-4-e4b-it")?.capabilities.contains("streaming") ?? false,
            "resetToBundledCatalog restores the shared vendored catalog for later tests"
        )
    }

    // A schema-valid runtime catalog carrying a single gemma-4 model with the given
    // capability tags, used to simulate `refreshProviderRegistryFromRuntime`. Mirrors
    // the full provider-catalog.v3 shape (see `minimalCatalogJSON`) so it decodes
    // identically to a real runtime catalog. Large JSON literal:
    // swiftlint:disable:next function_body_length
    private func runtimeCatalogJSON(gemmaCapabilityTags: [String]) throws -> Data {
        let tags = gemmaCapabilityTags.map { "\"\($0)\"" }.joined(separator: ", ")
        return try currentCatalogFixture(Data("""
        {
          "generated_by": "provider-registry-test",
          "providers": [
            {
              "id": "huggingface",
              "display_name": "HF",
              "icon": null,
              "classification": "hosted",
              "endpoint": {
                "base_url": "https://router.huggingface.co/v1",
                "base_url_env": null,
                "chat_endpoint": "/chat/completions",
                "completion_endpoint": null
              },
              "auth": {"style": "bearer", "header": null, "env": ["HF_TOKEN"], "required": true},
              "protocols": [],
              "features": [],
              "caveats": [],
              "rpm": null,
              "rate_limits": null,
              "local_runtime": null,
              "latency_p50_ms": null
            }
          ],
          "models": [
            {
              "id": "google/gemma-4-e4b-it",
              "name": "Gemma 4 E4B",
              "display_name": "Gemma 4 E4B",
              "operations": ["text_generation"],
              "provider": "huggingface",
              "aliases": ["gemma4-e4b"],
              "context_window": 131072,
              "modalities": {"input": ["text"], "output": ["text"]},
              "tool_support": {
                "native": true,
                "text": true,
                "preferred_format": null,
                "parity": null,
                "parity_notes": null,
                "empirical_parity": null,
                "tool_search": [],
                "max_tools": null
              },
              "structured_output": "none",
              "format_preferences": {
                "prefers_xml_scaffolding": false,
                "prefers_markdown_scaffolding": true,
                "structured_output_mode": "none",
                "supports_assistant_prefill": false,
                "prefers_role_developer": false,
                "prefers_xml_tools": false,
                "thinking_block_style": "none"
              },
              "reasoning": {
                "modes": [],
                "effort_supported": false,
                "effort_levels": [],
                "none_supported": false,
                "interleaved_supported": false,
                "preserve_thinking": false
              },
              "prompt_cache": false,
              "pricing": null,
              "deprecation": {"status": "active", "note": null, "superseded_by": null},
              "availability": "serverless",
              "quality_tags": [],
              "capability_tags": [\(tags)],
              "family": "gemma",
              "lineage": "gemma4",
              "complementary_with": [],
              "avoid_as_reviewer_for": [],
              "tier": "mid",
              "open_weight": null,
              "strengths": [],
              "benchmarks": {},
              "serving_tiers": []
            }
          ],
          "aliases": [],
          "variants": [],
          "families": [],
          "qc_defaults": {}
        }
        """.utf8))
    }
}

private func currentCatalogFixture(_ data: Data) throws -> Data {
    let bundled = try JSONDecoder().decode(
        HarnProviderCatalog.self, from: ProviderRegistry.bundledCatalogLoad().get()
    )
    var fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    fixture["schema_version"] = bundled.schemaVersion
    fixture["schema"] = bundled.schema
    return try JSONSerialization.data(withJSONObject: fixture, options: .sortedKeys)
}

private let rawMinimalCatalogJSON = Data(
    """
    {
      "generated_by": "provider-registry-test",
      "providers": [
        {
          "id": "runtime",
          "display_name": "Runtime",
          "icon": null,
          "classification": "hosted",
          "endpoint": {
            "base_url": "https://runtime.example.test/v1",
            "base_url_env": null,
            "chat_endpoint": "/chat/completions",
            "completion_endpoint": null
          },
          "auth": {
            "style": "none",
            "header": null,
            "env": [],
            "required": false
          },
          "protocols": [],
          "features": [],
          "caveats": [],
          "rpm": null,
          "rate_limits": null,
          "local_runtime": null,
          "latency_p50_ms": null
        }
      ],
      "models": [
        {
          "id": "runtime-model",
          "name": "Runtime Model",
          "display_name": "Runtime Model",
          "operations": ["text_generation"],
          "provider": "runtime",
          "aliases": ["runtime-model"],
          "context_window": 8192,
          "modalities": {"input": ["text"], "output": ["text"]},
          "tool_support": {
            "native": false,
            "text": true,
            "preferred_format": null,
            "parity": null,
            "parity_notes": null,
            "empirical_parity": null,
            "tool_search": [],
            "max_tools": null
          },
          "structured_output": "none",
          "format_preferences": {
            "prefers_xml_scaffolding": false,
            "prefers_markdown_scaffolding": true,
            "structured_output_mode": "none",
            "supports_assistant_prefill": false,
            "prefers_role_developer": false,
            "prefers_xml_tools": false,
            "thinking_block_style": "none"
          },
          "reasoning": {
            "modes": [],
            "effort_supported": false,
            "effort_levels": [],
            "none_supported": false,
            "interleaved_supported": false,
            "preserve_thinking": false
          },
          "prompt_cache": false,
          "pricing": null,
          "deprecation": {
            "status": "active",
            "note": null,
            "superseded_by": null
          },
          "availability": "serverless",
          "quality_tags": [],
          "capability_tags": ["streaming"],
          "family": "runtime",
          "lineage": "runtime",
          "complementary_with": [],
          "avoid_as_reviewer_for": [],
          "tier": "small",
          "open_weight": null,
          "strengths": [],
          "benchmarks": {},
          "serving_tiers": []
        }
      ],
      "aliases": [
        {
          "name": "runtime-model",
          "model_id": "runtime-model",
          "provider": "runtime",
          "tool_format": null,
          "tool_calling": null
        }
      ],
      "variants": [],
      "families": [],
      "qc_defaults": {"runtime": "runtime-model"}
    }
    """.utf8
)
