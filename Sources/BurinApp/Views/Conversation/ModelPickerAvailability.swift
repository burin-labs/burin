//
//  ModelPickerAvailability.swift
//  BurinApp
//
//  Readiness facets for searchable model pickers. Catalog identity stays in
//  ProviderRegistry; this type only projects host credential readiness into browse order, badges, and the "what's missing" line.
//

import Foundation
import BurinCore

/// Where a model's supply comes from, and therefore whether picking it will
/// work right now. The badge wording answers "can I use this", not "what kind
/// of model is this" — a chip reading "direct key" left it ambiguous whether a
/// key was required or already present.
enum ModelPickerAvailability: Int, CaseIterable, Comparable {
    case configuredHosted
    case localInstalled
    case unavailable

    static func < (lhs: ModelPickerAvailability, rhs: ModelPickerAvailability) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Whether choosing a model with this supply will run without further setup.
    var isReady: Bool { self != .unavailable }

    var headerLabel: String {
        switch self {
        case .configuredHosted: return String(localized: "Your saved keys")
        case .localInstalled: return String(localized: "Running on this Mac")
        case .unavailable: return String(localized: "Needs setup")
        }
    }

    /// Short chip shown on each row. States key readiness rather than the
    /// supply mechanism, so a glance answers "is this usable".
    var badgeLabel: String {
        switch self {
        case .configuredHosted: return String(localized: "key saved")
        case .localInstalled: return String(localized: "on this Mac")
        case .unavailable: return String(localized: "needs key")
        }
    }

    /// Words that should find this supply in the picker's search box. The
    /// visible chip changed to state key readiness, so the older supply
    /// vocabulary ("managed", "direct key") lives here rather than being lost:
    /// renaming a label must not silently delete a search term people use.
    var searchSynonyms: [String] {
        switch self {
        case .configuredHosted: return ["direct key", "key saved", "configured", "hosted", "byok"]
        case .localInstalled: return ["local", "on this mac", "offline", "installed"]
        case .unavailable: return ["unavailable", "needs key", "missing key", "setup"]
        }
    }

    /// Tooltip that explains the supply in full, including what a direct key is.
    func helpText(provider: LLMProviderType) -> String {
        switch self {
        case .configuredHosted:
            return String(localized: "You have saved your \(provider.rawValue) API key, so Burin calls \(provider.rawValue) directly and \(provider.rawValue) bills you for usage.")
        case .localInstalled:
            return String(localized: "This model runs on this Mac. Nothing is sent to a provider and there is no per-token cost.")
        case .unavailable:
            return String(localized: "Burin has no way to reach \(provider.rawValue) yet. Save your \(provider.rawValue) API key below.")
        }
    }

    static func classify(
        provider: LLMProviderType,
        isDirectlyConfigured: Bool
    ) -> (availability: ModelPickerAvailability, reason: String?) {
        let catalogProvider = ProviderRegistry.shared.provider(named: provider.harnName)
        let isLocal = (catalogProvider?.classification.lowercased() ?? "") == "local"
            || provider == .ollama
            || provider == .local
            || provider == .llamacpp
            || provider == .mlx

        if isDirectlyConfigured {
            return (isLocal ? .localInstalled : .configuredHosted, nil)
        }
        if isLocal {
            return (.unavailable, "local runtime not ready")
        }
        let envKeys = catalogProvider?.authEnvKeys ?? []
        if !envKeys.isEmpty {
            return (.unavailable, "needs \(envKeys.joined(separator: "/"))")
        }
        return (.unavailable, "needs provider credential")
    }

    /// Where the requirement is being read. The requirement is the same either
    /// way; only the signpost to the API keys section differs, so both surfaces
    /// can share one owner instead of writing their own sentence.
    enum RequirementSurface {
        /// The settings pane, with the API keys section already on screen.
        case settingsAPIKeys
        /// Anywhere else in the product — the chat status banner, for one.
        case elsewhere
    }

    /// What the user has to do before this row will run, in product words. The
    /// environment-variable spelling stays in `unavailableReason` for
    /// diagnostics; this is the line a user-facing surface shows.
    static func requirementText(
        provider: LLMProviderType,
        availability: ModelPickerAvailability,
        surface: RequirementSurface = .settingsAPIKeys
    ) -> String? {
        guard availability == .unavailable else { return nil }
        switch provider {
        case .ollama, .local, .llamacpp, .mlx:
            return L10n.LLMPanelExt.startLocalRuntime(provider.rawValue)
        default:
            switch surface {
            case .settingsAPIKeys:
                return L10n.LLMPanelExt.addProviderKeyInPane(provider.rawValue)
            case .elsewhere:
                return L10n.LLMPanelExt.addProviderKey(provider.rawValue)
            }
        }
    }

    static func isUsable(
        provider: LLMProviderType,
        isDirectlyConfigured: Bool
    ) -> Bool {
        classify(provider: provider, isDirectlyConfigured: isDirectlyConfigured).availability != .unavailable
    }
}

struct ModelPickerBrowseRow: Identifiable, Hashable {
    let id: String
    let model: LLMModel
    let availability: ModelPickerAvailability
    let unavailableReason: String?
    let reasoningLabel: String?
    let logicalModel: String?
    let searchCorpus: String
    /// How prominently to offer this row, derived from catalog-owned facts.
    let curation: ModelCuration
    /// Row label that stays distinct when two catalog rows share a display name.
    let displayLabel: String
    /// What is missing before this row will run, in product words.
    let requirement: String?
    /// Catalog-declared successor for a retired row.
    let supersededBy: String?

    var servedRoute: String {
        "\(model.provider.harnName):\(model.id)"
    }

    var isReady: Bool { availability.isReady }
}

enum ModelPickerBrowseBuilder {
    @MainActor
    static func rows(
        from models: [LLMModel],
        isDirectlyConfigured: (LLMProviderType) -> Bool
    ) -> [ModelPickerBrowseRow] {
        let registry = ProviderRegistry.shared
        let recommended = ModelCatalogCuration.recommendedKeys(registry: registry)
        let labels = ModelCatalogCuration.disambiguatedLabels(for: models)
        return models.map { model in
            let configured = isDirectlyConfigured(model.provider)
            let classified = ModelPickerAvailability.classify(
                provider: model.provider,
                isDirectlyConfigured: configured
            )
            let entry = registry.modelEntry(id: model.id, provider: model.provider.harnName)
            let reasoningLevels = entry?.reasoningEffortLevels ?? []
            let reasoningLabel = reasoningLevels.isEmpty
                ? nil
                : String(localized: "effort \(reasoningLevels.joined(separator: "/"))")
            let logicalModel = entry?.logicalModel
            let capabilities = (entry?.capabilities ?? []).joined(separator: " ")
            let curation = ModelCatalogCuration.curation(
                for: model,
                recommended: recommended,
                registry: registry
            )
            let displayLabel = labels[ModelCatalogKey(model)] ?? (model.displayName ?? model.name)
            let tokens = [
                model.name,
                model.displayName ?? "",
                displayLabel,
                model.id,
                model.provider.rawValue,
                model.provider.harnName,
                classified.availability.badgeLabel,
                classified.availability.headerLabel,
                classified.availability.searchSynonyms.joined(separator: " "),
                curation.sectionTitle,
                reasoningLabel ?? "",
                logicalModel ?? "",
                capabilities,
                tokenize(model.name),
                tokenize(model.id),
                tokenize(logicalModel ?? "")
            ]
            return ModelPickerBrowseRow(
                id: "\(model.provider.harnName)/\(model.id)",
                model: model,
                availability: classified.availability,
                unavailableReason: classified.reason,
                reasoningLabel: reasoningLabel,
                logicalModel: logicalModel,
                searchCorpus: tokens.joined(separator: " ").lowercased(),
                curation: curation,
                displayLabel: displayLabel,
                requirement: ModelPickerAvailability.requirementText(
                    provider: model.provider,
                    availability: classified.availability
                ),
                supersededBy: curation == .legacy
                    ? ModelCatalogCuration.supersededByLabel(for: model, registry: registry)
                    : nil
            )
        }
        .sorted {
            if $0.curation != $1.curation {
                return $0.curation < $1.curation
            }
            if $0.availability != $1.availability {
                return $0.availability < $1.availability
            }
            if $0.model.provider.rawValue != $1.model.provider.rawValue {
                return $0.model.provider.rawValue.localizedCaseInsensitiveCompare(
                    $1.model.provider.rawValue
                ) == .orderedAscending
            }
            return $0.displayLabel.localizedCaseInsensitiveCompare($1.displayLabel) == .orderedAscending
        }
    }

    static func matches(_ row: ModelPickerBrowseRow, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        let needles = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        return needles.allSatisfy { row.searchCorpus.contains($0) }
    }

    private static func tokenize(_ value: String) -> String {
        value
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: ".", with: " ")
    }
}
