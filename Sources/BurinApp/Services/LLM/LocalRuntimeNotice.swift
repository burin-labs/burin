//
//  LocalRuntimeNotice.swift
//  burin
//

import BurinCore
import Foundation

/// The product words for a local runtime problem BurinCore classified.
///
/// One owner, so the chat and the model-status banner cannot disagree about the
/// same fact — they did, and the banner was the one that was right: it said
/// "Ollama is not running. Install from ollama.com or run `ollama serve`…"
/// while the chat path said "Ollama not reachable: <URLError text>" (#6669).
///
/// A terminal command survives here only where it *is* the remedy: Ollama and
/// llama-server are things a person starts on this Mac. A repo-relative script
/// path, a `brew install` transcript, and an environment variable are not
/// remedies for someone running the app, so those stay in the diagnostic.
enum LocalRuntimeNotice {
    static func message(for problem: LocalRuntimeProblem) -> String {
        switch problem {
        case .notRunning(let kind, _):
            return notRunning(kind)
        case .unreadableModelList(let kind, _):
            return L10n.LLMPanelExt.localRuntimeUnreadable(name(kind))
        case .modelNotServed(let kind, let model, let available):
            return modelNotServed(kind: kind, model: model, available: available)
        case .couldNotStart(let kind, _):
            return L10n.LLMPanelExt.localRuntimeCouldNotStart(name(kind))
        }
    }

    /// What a reachable Ollama means for the selected model. The membership is
    /// the host core's verdict, the same rule the terminal uses, so an installed
    /// tag that merely shares a prefix never reads as the selected model.
    static func ollamaInventory(
        _ membership: SelectedLocalModelStatus.Membership,
        selected model: String
    ) -> String? {
        switch membership {
        case .installed, .installedBelowRecommended:
            return nil
        case .missing:
            return L10n.LLMPanelExt.modelNotFound(model)
        case .noSupportedInstalled(let recommended):
            return L10n.LLMPanelExt.noSupportedLocalModel(recommended)
        }
    }

    static func notRunning(_ kind: LocalRuntimeKind) -> String {
        switch kind {
        case .ollama:
            return L10n.LLMPanelExt.ollamaNotRunning
        case .llamaServer:
            return L10n.LLMPanelExt.llamaServerNotRunning
        }
    }

    static func name(_ kind: LocalRuntimeKind) -> String {
        switch kind {
        case .ollama: return "Ollama"
        case .llamaServer: return "llama-server"
        }
    }

    private static func modelNotServed(
        kind: LocalRuntimeKind,
        model: String,
        available: [String]
    ) -> String {
        switch kind {
        case .ollama:
            // Ollama can fetch a model it does not have, so the remedy is the
            // download rather than a list of substitutes.
            return L10n.LLMPanelExt.modelNotFound(model)
        case .llamaServer:
            // llama-server serves whatever it was launched with, so the useful
            // remedy is what it currently has.
            guard let first = available.first else {
                return L10n.LLMPanelExt.llamaServerModelNotServed(model)
            }
            return L10n.LLMPanelExt.llamaServerModelNotServedWithAlternative(model, first)
        }
    }
}
