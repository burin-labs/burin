//
//  ModelPickerSelection.swift
//  BurinApp
//
//  One selection model shared by every model-picker surface.
//

import Foundation
import BurinCore

/// The picker offers two mutually exclusive answers to "which model runs the
/// next turn": let Burin choose, or pin an explicit model. `ModelRegistry`
/// keeps those on two axes — `selectionPreference` for the model and
/// `selectedReasoningEffort` for the thinking budget — and a surface that reads
/// only the effort axis lets the Automatic card and a model row both draw a
/// checkmark. This type is the single reader every surface asks, so
/// supersession holds structurally instead of by convention at each call site.
@MainActor
struct ModelPickerSelection: Equatable {
    /// Burin resolves the model from the catalog default for the current
    /// supply. Mutually exclusive with any explicit row.
    let isAutomatic: Bool

    /// A transient preflight fallback replaced the preferred route for this
    /// turn. The saved preference is untouched and retried next turn.
    let isFallback: Bool

    /// The route that will actually run: the fallback under `isFallback`,
    /// otherwise the resolved preference.
    let provider: LLMProviderType
    let modelID: String
    let reasoningEffort: String?

    init(registry: ModelRegistry) {
        let fellBack = registry.selectionFallbackReason != nil
        self.isFallback = fellBack
        self.isAutomatic = registry.selectionPreference == .automatic && !fellBack
        self.provider = registry.selectedProvider
        self.modelID = registry.selectedModelId
        self.reasoningEffort = registry.effectiveSelectedReasoningEffort
    }

    /// Whether a catalog row reads as the current selection. False whenever
    /// Automatic is selected, which is what keeps the two from co-selecting.
    func isSelectedModel(provider: LLMProviderType, modelID: String) -> Bool {
        guard !isAutomatic else { return false }
        return self.provider == provider && self.modelID == modelID
    }

    /// Whether a family-grid cell or preset reads as the current selection.
    /// Cells additionally pin a reasoning effort, so an effort mismatch on the
    /// same model is a different selection.
    func isSelectedFamilySelection(_ selection: ProviderRegistry.ModelFamilySelection) -> Bool {
        guard !isAutomatic,
              let provider = LLMProviderType.fromRegistryName(selection.provider) else {
            return false
        }
        return self.provider == provider
            && modelID == selection.modelID
            && reasoningEffort == selection.reasoningEffort
    }

    /// Plain-language answer to "what is selected right now", for the picker
    /// header and for accessibility values.
    func effectiveLabel(modelDisplayName: String) -> String {
        if isFallback { return String(localized: "Running \(modelDisplayName) after a fallback") }
        if isAutomatic { return String(localized: "Automatic — Burin picked \(modelDisplayName)") }
        return modelDisplayName
    }
}
