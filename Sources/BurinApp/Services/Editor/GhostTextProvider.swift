//
//  GhostTextProvider.swift
//  burin
//
//  Ghost text (inline code suggestions) via Harn pipeline.
//  Uses llm_completion FIM builtin which handles provider-specific endpoints natively.
//

import Foundation
import BurinCore

// MARK: - Protocol

protocol GhostTextProvider: Sendable {
    var modelID: String { get }
    var providerName: String { get }

    func complete(prefix: String, suffix: String, language: String, path: String) async -> GhostTextCompletion?
}

struct GhostTextCompletion: Sendable {
    let suggestion: String?
    let provider: String
    let model: String
    let usage: InlineCompletionUsage
}

// MARK: - Harn Pipeline Provider

/// Ghost text provider that uses Harn's native llm_completion for fill-in-the-middle.
/// Replaces the per-provider HTTP implementations — Harn handles Anthropic/OpenAI/Ollama natively.
struct HarnGhostTextProvider: GhostTextProvider {
    let projectRoot: String
    let route: CompletionModelRoute

    var modelID: String { route.modelID }
    var providerName: String { route.providerName }

    func complete(prefix: String, suffix: String, language: String, path: String) async -> GhostTextCompletion? {
        // Resolving the provider environment stages a credential into Harn's
        // keyring, which blocks on the system keychain. It happens here, inside
        // the asynchronous request, so choosing a provider never blocks the
        // keystroke that asked for a completion (bc#6609).
        let runner = await LightweightPipelineRunner(
            projectRoot: projectRoot,
            extraEnvironment: CompletionModelSettings.harnEnvironment(for: route)
        )

        let result = try? await runner.run(
            pipeline: "oneshot/ghost-text",
            input: .dict([
                "prefix": .string(prefix),
                "suffix": .string(suffix),
                "language": .string(language),
                "path": .string(path),
                "selected_model": .string(route.modelID),
                "selected_provider": .string(route.providerName)
            ]),
            timeout: 5
        )

        guard let result, let completion = try? InlineCompletionResult.decode(result) else { return nil }
        return GhostTextCompletion(
            suggestion: sanitize(completion.text), provider: completion.provider,
            model: completion.model, usage: completion.usage
        )
    }
}

// MARK: - Provider Selection

/// Selects a ghost-text provider based on the dedicated completion route.
/// The `defaults` parameter defaults to `UserDefaults.standard` in production
/// but lets tests pass an isolated suite so parallel runs do not share keys.
@MainActor
func selectGhostTextProvider(
    defaults: UserDefaults = .standard,
    projectRoot: String? = nil
) -> GhostTextProvider? {
    let route = CompletionModelSettings.route(defaults: defaults)
    guard CompletionModelSettings.isRouteAvailable(route, defaults: defaults) else {
        return nil
    }

    return HarnGhostTextProvider(
        projectRoot: projectRoot?.trimmedNonEmpty ?? NSHomeDirectory(),
        route: route
    )
}

// MARK: - Helpers

private func sanitize(_ raw: String) -> String? {
    let suggestion = raw.trimmingCharacters(in: .whitespacesAndNewlines)

    if suggestion.isEmpty
        || suggestion.hasPrefix("```")
        || suggestion.hasPrefix("I ")
        || suggestion.hasPrefix("The ")
        || suggestion.hasPrefix("Here")
        || suggestion.hasPrefix("This ") {
        return nil
    }

    return suggestion
}
