//
//  FoundationModelsTextBackend.swift
//  burin
//
//  FoundationModels-backed implementation of `OnDeviceTextBackend` (issue
//  #1465). Maps Apple's on-device language model into Burin's portable
//  availability vocabulary and produces typed (`@Generable`) output so titles
//  and other short-text tasks come back parse-free and schema-valid.
//
//  Gated on `canImport(FoundationModels)` + macOS 26 so the rest of the app
//  compiles and runs on older OSes (where `makeDefaultBackend()` selects the
//  unavailable backend instead).
//

#if canImport(FoundationModels)
import Foundation
import FoundationModels

@available(macOS 26.0, *)
final class FoundationModelsTextBackend: OnDeviceTextBackend, @unchecked Sendable {
    /// Instructions shared by every short-text session. Kept terse — the model
    /// is small and over-long instructions crowd the 4K window.
    private static let titleInstructions = """
    You write concise titles for coding-assistant conversations. \
    Given the user's first message, reply with a 3–6 word title in sentence \
    case that names the task. No quotes, no trailing punctuation, no preamble.
    """

    /// Retained solely to keep prewarmed model assets resident; generation uses
    /// fresh, stateless sessions so transcripts never accumulate. Touched only
    /// from the main actor via `prewarm()`.
    private var prewarmSession: LanguageModelSession?

    var availability: OnDeviceTextAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(.deviceNotEligible)
            case .appleIntelligenceNotEnabled:
                return .unavailable(.intelligenceNotEnabled)
            case .modelNotReady:
                return .unavailable(.modelNotReady)
            @unknown default:
                return .unavailable(.modelNotReady)
            }
        @unknown default:
            // An entirely unknown availability state: treat as a silent "no"
            // rather than a perpetual "preparing" nudge.
            return .unavailable(.frameworkUnavailable)
        }
    }

    func prewarm() {
        guard availability.isAvailable else { return }
        let session = prewarmSession ?? LanguageModelSession(instructions: Self.titleInstructions)
        prewarmSession = session
        session.prewarm()
    }

    func generate(_ task: OnDeviceTextTask) async throws -> String {
        switch task {
        case .conversationTitle(let seed):
            return try await generateTitle(seed: seed)
        }
    }

    private func generateTitle(seed: String) async throws -> String {
        let session = LanguageModelSession(instructions: Self.titleInstructions)
        let response = try await session.respond(
            to: seed,
            generating: GeneratedTitle.self,
            options: GenerationOptions(temperature: 0.3)
        )
        let title = response.content.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw OnDeviceTextError.emptyResult }
        return title
    }
}

/// Typed output schema for conversation titles. `@Generable` lets the model emit
/// structured, schema-valid output with no JSON parsing on our side.
@available(macOS 26.0, *)
@Generable
private struct GeneratedTitle {
    @Guide(description: "A 3 to 6 word title in sentence case naming the task. No quotes or trailing punctuation.")
    var title: String
}
#endif
