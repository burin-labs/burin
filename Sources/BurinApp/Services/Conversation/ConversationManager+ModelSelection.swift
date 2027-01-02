//
//  ConversationManager+ModelSelection.swift
//  burin
//
//  Normalizes model metadata before it crosses into Harn runtime inputs.
//

import Foundation
import BurinCore

extension ConversationManager {
    static func applyModelSelectionMetadata(to payload: inout [String: HarnValue]) {
        guard let selected = payload["selected_model"]?.asString.trimmedNonEmpty else { return }
        let registry = ProviderRegistry.shared
        let resolved = registry.resolve(modelID: selected)
        let canonicalID = resolved?.modelID ?? selected
        let providerName = resolved?.provider
            ?? ModelRegistry.shared.allModels.first(where: { $0.id == canonicalID || $0.id == selected })?.provider.harnName
        let catalogEntry = providerName.flatMap {
            registry.modelEntry(id: canonicalID, provider: $0)
        } ?? registry.modelEntry(id: canonicalID)
        let uiModel = ModelRegistry.shared.allModels.first {
            $0.id == canonicalID && (providerName == nil || $0.provider.harnName == providerName)
        } ?? ModelRegistry.shared.allModels.first { $0.id == canonicalID || $0.id == selected }

        payload["selected_model"] = .string(canonicalID)
        payload["selected_model_id"] = .string(canonicalID)
        payload["selected_reasoning_policy"] = .string("auto")
        let selectedRegistryModel = ModelRegistry.shared.selectedModel
        let isSelectedRoute = canonicalID == selectedRegistryModel.id
            && (providerName == nil || providerName == selectedRegistryModel.provider.harnName)
        if isSelectedRoute, let effort = ModelRegistry.shared.effectiveSelectedReasoningEffort {
            payload["selected_reasoning_effort"] = .string(effort)
        } else {
            payload.removeValue(forKey: "selected_reasoning_effort")
        }
        if let providerName {
            payload["selected_provider"] = .string(providerName)
            payload["selected_model_provider"] = .string(providerName)
        }
        if let contextWindow = effectiveModelContextWindow(
            catalogEntry: catalogEntry,
            uiModel: uiModel,
            providerName: providerName
        ) {
            payload["selected_model_context_window"] = .int(contextWindow)
        }

        payload["selected_model_supports_vision"] = .bool(
            catalogEntry?.capabilities.contains("vision") ?? uiModel?.supportsVision ?? false
        )
        payload["selected_model_supports_tools"] = .bool(
            catalogEntry?.capabilities.contains("tools") ?? uiModel?.supportsTools ?? false
        )

        if let toolFormat = resolved?.toolFormat {
            payload["selected_tool_format"] = .string(toolFormat)
        } else {
            payload.removeValue(forKey: "selected_tool_format")
        }
        payload.removeValue(forKey: "selected_thinking")
    }

    func effectiveContextWindow(for model: LLMModel) -> Int {
        if model.provider == .ollama {
            return OllamaRuntimeSettings.resolvedNumCtx()
        }
        if model.provider == .llamacpp {
            return OllamaRuntimeSettings.explicitNumCtx() ?? model.effectiveContextWindow
        }
        return model.effectiveContextWindow
    }

    private static func effectiveModelContextWindow(
        catalogEntry: ProviderRegistry.ModelEntry?,
        uiModel: LLMModel?,
        providerName: String?
    ) -> Int? {
        if providerName == "ollama" || uiModel?.provider == .ollama {
            return OllamaRuntimeSettings.resolvedNumCtx()
        }
        if providerName == "llamacpp" || uiModel?.provider == .llamacpp {
            return OllamaRuntimeSettings.explicitNumCtx() ?? catalogEntry?.effectiveContextWindow ?? uiModel?.effectiveContextWindow
        }
        return catalogEntry?.effectiveContextWindow ?? uiModel?.effectiveContextWindow
    }
}
