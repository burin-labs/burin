//
//  ModelCatalogCuration.swift
//  BurinApp
//
//  Curation and disambiguated naming derived from catalog-owned facts.
//

import Foundation
import BurinCore

/// How prominently a catalog row should be offered. Every value is derived
/// from facts the provider catalog already owns — never from a list of model
/// identifiers kept in the host — so a catalog change moves the picker without
/// a code change.
///
/// - `recommended`: the catalog points at this model itself, either through a
///   named variant (`fast`, `balanced`, `high-reasoning`, …) or a model-family
///   preset.
/// - `current`: an active row nothing points at. Reachable, not promoted.
/// - `legacy`: `deprecation.status == "deprecated"`. Still selectable, because
///   a saved choice must keep working, but folded away by default.
enum ModelCuration: Int, Comparable, CaseIterable {
    case recommended
    case current
    case legacy

    static func < (lhs: ModelCuration, rhs: ModelCuration) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var sectionTitle: String {
        switch self {
        case .recommended: return String(localized: "Recommended")
        case .current: return String(localized: "All models")
        case .legacy: return String(localized: "Older models")
        }
    }
}

/// Identity of one catalog row, provider-qualified because the same model id
/// is served by more than one backend.
struct ModelCatalogKey: Hashable {
    let provider: String
    let modelID: String

    init(provider: String, modelID: String) {
        self.provider = provider
        self.modelID = modelID
    }

    init(_ model: LLMModel) {
        self.init(provider: model.provider.harnName, modelID: model.id)
    }
}

/// Derives the picker's curation and naming facts from the provider catalog.
///
/// Two catalog realities drive this. First, the catalog promotes models by
/// pointing at them from `variants` and from model-family presets; those
/// pointers are the recommendation, and reading them keeps the host free of a
/// hand-maintained shortlist. Second, several rows share a `display_name`
/// within one provider — two Claude Sonnet 3.5 snapshots, two Claude Sonnet
/// 4.5 selectors, several Ollama quantizations — and rendering `display_name`
/// alone makes them look like duplicate rows. The disambiguating detail is
/// already in `name`, so a collision falls back to it.
@MainActor
enum ModelCatalogCuration {
    /// Every model the catalog itself points at, via a named variant or a
    /// model-family preset.
    static func recommendedKeys(
        registry: ProviderRegistry = .shared
    ) -> Set<ModelCatalogKey> {
        var keys = Set<ModelCatalogKey>()
        for variant in registry.variants() {
            keys.insert(ModelCatalogKey(provider: variant.provider, modelID: variant.modelID))
        }
        for preset in registry.modelFamilyPresets() {
            keys.insert(
                ModelCatalogKey(
                    provider: preset.selection.provider,
                    modelID: preset.selection.modelID
                )
            )
        }
        return keys
    }

    static func curation(
        for model: LLMModel,
        recommended: Set<ModelCatalogKey>,
        registry: ProviderRegistry = .shared
    ) -> ModelCuration {
        let entry = registry.modelEntry(id: model.id, provider: model.provider.harnName)
        if entry?.isDeprecated == true { return .legacy }
        return recommended.contains(ModelCatalogKey(model)) ? .recommended : .current
    }

    /// Row labels that stay distinguishable within a provider, falling back
    /// through progressively more specific catalog facts.
    ///
    /// `display_name` reads best but collides — two Claude Sonnet 3.5
    /// snapshots, two Claude Sonnet 4.5 selectors, several Ollama and MLX
    /// quantizations — and a colliding label is what made the pane look like it
    /// listed the same model twice. `name` usually carries the distinguishing
    /// snapshot date or variant suffix, but for a few pairs it collides too, so
    /// the last resort is the model id, which the catalog guarantees is unique.
    static func disambiguatedLabels(for models: [LLMModel]) -> [ModelCatalogKey: String] {
        func tally(_ chosen: [ModelCatalogKey: String]) -> [String: Int] {
            var counts: [String: Int] = [:]
            for (key, label) in chosen {
                counts["\(key.provider)\u{1F}\(label)", default: 0] += 1
            }
            return counts
        }
        func collides(_ counts: [String: Int], _ key: ModelCatalogKey, _ label: String) -> Bool {
            (counts["\(key.provider)\u{1F}\(label)"] ?? 0) > 1
        }

        var labels: [ModelCatalogKey: String] = [:]
        for model in models {
            labels[ModelCatalogKey(model)] = model.displayName ?? model.name
        }

        var counts = tally(labels)
        for model in models {
            let key = ModelCatalogKey(model)
            guard let current = labels[key], collides(counts, key, current) else { continue }
            labels[key] = model.name
        }

        counts = tally(labels)
        for model in models {
            let key = ModelCatalogKey(model)
            guard let current = labels[key], collides(counts, key, current) else { continue }
            labels[key] = "\(model.name) (\(model.id))"
        }
        return labels
    }

    /// Plain-language replacement pointer for a retired row, e.g.
    /// "Replaced by Claude Sonnet 4.6". nil when the catalog names no successor.
    static func supersededByLabel(
        for model: LLMModel,
        registry: ProviderRegistry = .shared
    ) -> String? {
        let entry = registry.modelEntry(id: model.id, provider: model.provider.harnName)
        guard let successorID = entry?.deprecationSupersededBy, !successorID.isEmpty else {
            return nil
        }
        let successor = registry.modelEntry(id: successorID)
        return String(localized: "Replaced by \(successor?.displayName ?? successorID)")
    }
}
