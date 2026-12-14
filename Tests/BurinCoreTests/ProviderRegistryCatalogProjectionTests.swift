import Foundation
import XCTest
@testable import BurinCore

final class ProviderRegistryCatalogProjectionTests: XCTestCase {
    func testBundledCatalogProjectsEveryProviderModelAndAlias() throws {
        let data = try XCTUnwrap(ProviderRegistry.bundledCatalogData())
        let catalog = try JSONDecoder().decode(HarnProviderCatalog.self, from: data)
        XCTAssertFalse(catalog.providers.isEmpty)
        XCTAssertFalse(catalog.models.isEmpty)
        XCTAssertFalse(catalog.aliases.isEmpty)
        let registry = ProviderRegistry.bundledCatalogRegistry()
        XCTAssertNil(registry.catalogLoadError)
        XCTAssertEqual(projectionFailures(registry, catalog), [])
        XCTAssertNil(registry.alias(named: "fixture-absent-alias"))
        XCTAssertNil(registry.modelEntry(id: "fixture-absent-model"))
        XCTAssertNil(registry.qcDefaultModel(provider: "fixture-absent-provider"))
    }

    func testProjectionCheckDetectsChangedProviderAndModelMetadata() throws {
        let data = try XCTUnwrap(ProviderRegistry.bundledCatalogData())
        let catalog = try JSONDecoder().decode(HarnProviderCatalog.self, from: data)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var providers = try XCTUnwrap(json["providers"] as? [[String: Any]])
        var models = try XCTUnwrap(json["models"] as? [[String: Any]])
        let provider = try XCTUnwrap(catalog.providers.first)
        let model = try XCTUnwrap(catalog.models.first)
        providers[0]["display_name"] = provider.displayName + " changed"
        models[0]["context_window"] = model.contextWindow + 1
        json["providers"] = providers
        json["models"] = models
        let loaded = ProviderRegistry.loadCatalog(from: try JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(loaded.error)
        let changed = ProviderRegistry(storage: loaded.storage)
        XCTAssertEqual(projectionFailures(changed, catalog), [
            "model.\(model.provider).\(model.id).contextWindow",
            "provider.\(provider.id).displayName"
        ].sorted())
    }

    private func projectionFailures(_ registry: ProviderRegistry, _ catalog: HarnProviderCatalog) -> [String] {
        var failures: [String] = []
        func check<T: Equatable>(_ actual: T, _ expected: T, _ field: String) {
            if actual != expected { failures.append(field) }
        }
        check(registry.providers().count, catalog.providers.count, "providers.count")
        check(registry.modelCatalog().count, catalog.models.count, "models.count")
        check(registry.aliases(), catalog.aliases.sorted { $0.name < $1.name }, "aliases")
        for alias in catalog.aliases {
            check(registry.alias(named: alias.name), alias, "alias.\(alias.name)")
            // Variants intentionally take precedence over same-named aliases.
            if catalog.variants.contains(where: { $0.id.lowercased() == alias.name.lowercased() }) { continue }
            let resolved = registry.resolve(modelID: alias.name)
            check(resolved?.provider, alias.provider, "alias.\(alias.name).provider")
            check(resolved?.modelID, alias.modelID, "alias.\(alias.name).modelID")
            let model = catalog.models.first { $0.provider == alias.provider && $0.id == alias.modelID }
            let formats = [alias.toolFormat, model?.toolSupport.preferredFormat].compactMap {
                $0?.trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
            let fallback = model?.toolSupport.native == true ? "native" : model?.toolSupport.text == true ? "json" : nil
            check(resolved?.toolFormat, formats.first ?? fallback, "alias.\(alias.name).toolFormat")
        }
        for provider in catalog.providers {
            let key = "provider.\(provider.id)"
            guard let actual = registry.provider(named: provider.id) else {
                failures.append(key)
                continue
            }
            check(actual.displayName, provider.displayName, key + ".displayName")
            check(actual.authEnvKeys, provider.auth.env, key + ".authEnvKeys")
            check(actual.authRequired, provider.auth.required, key + ".authRequired")
            check(actual.baseURLEnvKey, provider.endpoint.baseURLEnv, key + ".baseURLEnvKey")
            check(actual.rateLimits, provider.rateLimits, key + ".rateLimits")
            check(registry.qcDefaultModel(provider: provider.id), catalog.qcDefaults[provider.id], key + ".qcDefault")
            check(registry.userFacingAliases(provider: provider.id),
                  catalog.aliases.filter { $0.provider == provider.id }.sorted { $0.name < $1.name }, key + ".aliases")
        }
        for model in catalog.models {
            let key = "model.\(model.provider).\(model.id)"
            guard let actual = registry.modelEntry(id: model.id, provider: model.provider) else {
                failures.append(key)
                continue
            }
            check(actual.contextWindow, model.contextWindow, key + ".contextWindow")
            check(actual.tier, model.tier, key + ".tier")
            check(actual.pricing, model.pricing, key + ".pricing")
            check(actual.rateLimits, model.rateLimits, key + ".rateLimits")
            check(actual.performance?.outputTokensPerSec, model.performance?.outputTokensPerSec, key + ".outputTokensPerSec")
            check(actual.performance?.timeToAnswerS, model.performance?.timeToAnswerS, key + ".timeToAnswerS")
            check(actual.performance?.sourceURL, model.performance?.sourceURL, key + ".performanceSourceURL")
            check(actual.capabilities.contains("vision"),
                  model.capabilityTags.contains("vision") || model.modalities.input.contains("image"), key + ".vision")
            check(actual.capabilities.contains("prompt_caching"),
                  model.capabilityTags.contains("prompt_caching") || model.promptCache, key + ".promptCaching")
            check(actual.reasoningEffortLevels, model.reasoning.effortLevels, key + ".reasoningEffortLevels")
            check(actual.toolPreferredFormat, model.toolSupport.preferredFormat, key + ".toolPreferredFormat")
            let fast = model.servingTiers.first { $0.id == "fast" }
            check(actual.fastMode?.param, fast?.request?.param, key + ".fastMode.param")
            check(actual.fastMode?.value, fast?.request?.value, key + ".fastMode.value")
            if catalog.models.first(where: { $0.id == model.id })?.provider == model.provider {
                check(registry.pricing(for: model.id), model.pricing, key + ".pricingLookup")
            }
        }
        return failures.sorted()
    }
}
