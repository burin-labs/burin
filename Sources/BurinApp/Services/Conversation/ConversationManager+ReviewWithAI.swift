import Foundation
import BurinCore

extension ConversationManager {
    /// Starts an agent review turn for a pull request, for the "Review with AI"
    /// button. The agent has `gh` and git, so it only needs the number. This
    /// does not submit a review on GitHub.
    func startReviewWithAITurn(prNumber: Int) {
        guard provider != nil, !isProcessing else { return }
        // Surface the chat so the user sees the review turn begin.
        NotificationCenter.default.post(name: .focusAIChat, object: self)
        sendMessage(Self.reviewWithAIPrompt(prNumber: prNumber), displayText: "Review PR #\(prNumber)")
    }

    nonisolated static func reviewWithAIPrompt(prNumber: Int) -> String {
        """
        Review GitHub pull request #\(prNumber) for this repository.

        Use `gh pr diff \(prNumber)` and `gh pr view \(prNumber)` to read the \
        change, then give a focused code review: summarize what the PR does, \
        call out correctness bugs, risky edits, and missing test coverage, and \
        cite specific files and lines. This is advisory — do not submit a \
        GitHub review or push any changes; just report your findings in chat.
        """
    }
}
