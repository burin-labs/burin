import Foundation
import BurinCore

extension ConversationManager {
    /// Observes `.reviewWithAI` posted by the GitHub PR detail view's "Review
    /// with AI" button and seeds an agent review turn for the named PR. The
    /// agent already has `gh`/git tooling, so we hand it a focused review
    /// objective referencing the PR number and let the normal send pipeline
    /// (`sendMessage`) run the loop. Advisory: it kicks off a chat turn, it
    /// does not auto-submit a GitHub review.
    func startObservingReviewWithAI() {
        if let token = reviewWithAIObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
        let token = NotificationCenter.default.addObserver(
            forName: .reviewWithAI,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let prNumber = notification.userInfo?["prNumber"] as? Int else {
                return
            }
            MainActor.assumeIsolated {
                self.startReviewWithAITurn(prNumber: prNumber)
            }
        }
        reviewWithAIObserverToken = token
    }

    func startReviewWithAITurn(prNumber: Int) {
        guard provider != nil, !isProcessing else { return }
        // Surface the chat so the user sees the review turn begin.
        NotificationCenter.default.post(name: .focusAIChat, object: nil)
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
