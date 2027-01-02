//
//  CodeReviewService.swift
//  burin
//
//  Orchestrates agent-powered branch code review.
//  Runs an isolated single-turn LLM call (no agent loop) to review
//  the diff between the current feature branch and main/master.
//

import BurinCore
import Combine
import Foundation

@MainActor
class CodeReviewService: ObservableObject {
    @Published var isReviewing = false
    @Published var reviewResult: CodeReviewResult?
    @Published var reviewProgress = "Preparing review..."
    @Published var showReviewBanner = false
    @Published var showReviewPanel = false

    private var reviewTask: Task<Void, Never>?

    // MARK: - Public API

    func startReview(gitService: GitService) {
        guard !isReviewing else { return }

        let branch = gitService.currentBranch
        guard !branch.isEmpty else {
            NotificationManager.shared.addNotification(.info("No git branch detected"))
            return
        }

        guard branch != "main" && branch != "master" && branch != "HEAD" else {
            NotificationManager.shared.addNotification(.info("Already on the default branch — nothing to review"))
            return
        }

        showReviewBanner = false
        isReviewing = true
        reviewProgress = "Preparing review..."

        reviewTask = Task {
            await performReview(gitService: gitService, branch: branch)
        }
    }

    func cancelReview() {
        reviewTask?.cancel()
        reviewTask = nil
        isReviewing = false
    }

    func dismissBanner() {
        showReviewBanner = false
    }

    // MARK: - Review logic

    private struct DiffInfo {
        let baseBranch: String
        let review: DiffReview
        let commitsAhead: Int
    }

    /// Gathers the branch diff and validates that there are changes to review.
    private func gatherDiff(
        gitService: GitService, branch: String
    ) async -> DiffInfo? {
        guard gitService.projectRoot != nil else {
            isReviewing = false
            NotificationManager.shared.addNotification(.error("No project root"))
            return nil
        }

        reviewProgress = "Detecting base branch..."
        let baseBranch = await gitService.detectDefaultBranch()

        reviewProgress = "Checking commits..."
        let commitsAhead = await gitService.commitsAheadOfBase(baseBranch)
        guard commitsAhead > 0 else {
            isReviewing = false
            NotificationManager.shared.addNotification(.info("No commits ahead of \(baseBranch) — nothing to review"))
            return nil
        }

        reviewProgress = "Computing diff..."
        let review = DiffReview(await gitService.branchDiff(against: baseBranch))
        if review.diff.isEmpty {
            isReviewing = false
            NotificationManager.shared.addNotification(.info("No changes found between \(branch) and \(baseBranch)"))
            return nil
        }
        return DiffInfo(baseBranch: baseBranch, review: review, commitsAhead: commitsAhead)
    }

    private func performReview(gitService: GitService, branch: String) async {
        guard let diffInfo = await gatherDiff(
            gitService: gitService, branch: branch
        ) else { return }
        let baseBranch = diffInfo.baseBranch

        reviewProgress = "Reviewing changes..."

        guard let root = gitService.projectRoot else {
            isReviewing = false
            return
        }
        let response = await diffInfo.review.ask("oneshot/code-review", [
            "branch": .string(branch),
            "baseBranch": .string(baseBranch),
            "commitsAhead": .string("\(diffInfo.commitsAhead)")
        ], in: root)
        // A stopped review says nothing more, and a new one may already run.
        guard !Task.isCancelled else { return }
        isReviewing = false
        guard let response else { return }

        reviewResult = parseReviewResponse(response, branch: branch, baseBranch: baseBranch, note: diffInfo.review.note)
        showReviewPanel = true
    }

    // MARK: - Response parsing

    func parseReviewResponse(_ response: String, branch: String, baseBranch: String, note: String = "") -> CodeReviewResult {
        let json = (try? JSONSerialization.jsonObject(with: Data(extractJSON(from: response).utf8))) as? [String: Any] ?? [:]
        let suggestions = (json["suggestions"] as? [[String: Any]] ?? []).map { item in
            ReviewSuggestion(
                filePath: item["filePath"] as? String ?? "unknown",
                lineRange: item["lineRange"] as? [Int],
                severity: (item["severity"] as? String).flatMap(ReviewSeverity.init) ?? .suggestion,
                title: item["title"] as? String ?? "Untitled",
                description: item["description"] as? String ?? "",
                suggestedChange: item["suggestedChange"] as? String
            )
        }
        // An answer in another form is shown as it came, not as a review without findings.
        let summary = json["summary"] as? String ?? (suggestions.isEmpty ? response : "Review complete.")
        return CodeReviewResult(
            branch: branch,
            baseBranch: baseBranch,
            suggestions: suggestions,
            summary: [note, summary].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            timestamp: Date()
        )
    }

    func extractJSON(from text: String) -> String {
        // Strip markdown code fences if present (```json ... ``` or ``` ... ```)
        var cleaned = text
        if let fenceStart = cleaned.range(of: "```json"),
           let fenceEnd = cleaned.range(of: "```", range: fenceStart.upperBound..<cleaned.endIndex) {
            cleaned = String(cleaned[fenceStart.upperBound..<fenceEnd.lowerBound])
        } else if let fenceStart = cleaned.range(of: "```\n"),
                  let fenceEnd = cleaned.range(of: "```", range: fenceStart.upperBound..<cleaned.endIndex) {
            cleaned = String(cleaned[fenceStart.upperBound..<fenceEnd.lowerBound])
        }

        // Find the outermost JSON object
        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}") else {
            return text
        }
        return String(cleaned[start...end])
    }
}
