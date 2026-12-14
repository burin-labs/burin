//
//  ComposerSubmission.swift
//  burin
//

import Foundation

/// Where one agent-mode composer submission goes.
///
/// The composer owns *what the reader typed*. What happens to it while a turn
/// is already running belongs to `ConversationManager.sendMessage(_:)`, which
/// documents the contract: "Typing while the agent is running is steering
/// input, not stop… Hard-cancel stays a separate primitive surfaced via the
/// explicit Cancel button." The chat panel and the TUI already follow it.
///
/// Agent mode did not. It answered this question itself, with
/// `if runtime.isProcessing { conversation.cancelCurrentOperation(); return }`,
/// so pressing Return mid-run killed the turn and threw away the text that was
/// meant to redirect it.
///
/// There is deliberately no cancel case here. Stopping is a control the reader
/// aims at, not something a keystroke can reach, so a submission has no route
/// that ends a turn.
enum ComposerSubmission: Equatable {
    /// Nothing to send.
    case ignore
    /// Hand the text to `ConversationManager`, which starts a turn when the
    /// agent is idle and injects it as steering when a turn is in flight.
    case message(String)
    /// A new turn carrying the composer's attached images.
    case messageWithImages(String)

    static func route(
        text: String,
        hasAttachedImages: Bool,
        isAgentRunning: Bool
    ) -> ComposerSubmission {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            // An image with no words is a turn of its own, but there is no
            // way to steer with one: steering travels as text.
            return hasAttachedImages && !isAgentRunning ? .messageWithImages("") : .ignore
        }
        // Images stay in the composer while a turn runs rather than being
        // dropped by a channel that cannot carry them; they ride the next
        // full turn.
        if hasAttachedImages && !isAgentRunning { return .messageWithImages(trimmed) }
        return .message(trimmed)
    }
}
