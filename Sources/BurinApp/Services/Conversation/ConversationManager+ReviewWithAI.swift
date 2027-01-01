extension ConversationManager {
    /// Starts a chat turn that reviews `pullRequest`. Advisory: it reports in
    /// the chat and submits nothing to GitHub. Returns whether the turn began.
    @discardableResult
    func startReviewWithAITurn(of pullRequest: GitHubPR) -> Bool {
        guard provider != nil, !isProcessing else { return false }
        sendMessage(
            Self.reviewWithAIPrompt(number: pullRequest.number, repository: pullRequest.repository),
            displayText: "Review PR #\(pullRequest.number)"
        )
        return true
    }

    nonisolated static func reviewWithAIPrompt(number: Int, repository: String) -> String {
        """
        Review GitHub pull request #\(number) of \(repository).

        Use `gh pr diff \(number) --repo \(repository)` and `gh pr view \(number) --repo \(repository)` \
        to read the change, then give a focused code review: summarize what the PR does, \
        call out correctness bugs, risky edits, and missing test coverage, and \
        cite specific files and lines. This is advisory — do not submit a \
        GitHub review or push any changes; just report your findings in chat.
        """
    }
}
