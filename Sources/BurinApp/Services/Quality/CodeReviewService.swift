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
        let diff: String
        let commitsAhead: Int
        let truncationNote: String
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
        var diff = await gitService.branchDiff(against: baseBranch)
        if diff.isEmpty {
            isReviewing = false
            NotificationManager.shared.addNotification(.info("No changes found between \(branch) and \(baseBranch)"))
            return nil
        }

        var truncationNote = ""
        if diff.count > 50_000 {
            diff = truncateDiffAtFileBoundary(diff, maxLength: 50_000)
            truncationNote = "\n\nNote: The diff was truncated due to size. Some files may be omitted."
        }

        return DiffInfo(baseBranch: baseBranch, diff: diff, commitsAhead: commitsAhead, truncationNote: truncationNote)
    }

    private func performReview(gitService: GitService, branch: String) async {
        guard let diffInfo = await gatherDiff(
            gitService: gitService, branch: branch
        ) else { return }
        let baseBranch = diffInfo.baseBranch
        let diff = diffInfo.diff
        let commitsAhead = diffInfo.commitsAhead
        let truncationNote = diffInfo.truncationNote

        reviewProgress = "Reviewing changes..."

        guard let root = gitService.projectRoot else {
            isReviewing = false
            return
        }
        let runner = LightweightPipelineRunner(
            projectRoot: root,
            extraEnvironment: await HarnLLMEnvironment.build()
        )
        let fullResponse = try? await runner.run(
            pipeline: "oneshot/code-review",
            input: .dict([
                "diff": .string(diff + truncationNote),
                "branch": .string(branch),
                "baseBranch": .string(baseBranch),
                "commitsAhead": .string("\(commitsAhead)")
            ])
        )

        guard !Task.isCancelled, let fullResponse else {
            isReviewing = false
            return
        }

        // Parse response
        let result = parseReviewResponse(fullResponse, branch: branch, baseBranch: baseBranch)
        reviewResult = result
        isReviewing = false
        showReviewPanel = true
    }

    // MARK: - Response parsing

    func parseReviewResponse(_ response: String, branch: String, baseBranch: String) -> CodeReviewResult {
        // Try to extract JSON from the response
        let jsonString = extractJSON(from: response)

        guard let data = jsonString.data(using: .utf8) else {
            return fallbackResult(response, branch: branch, baseBranch: baseBranch)
        }

        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return fallbackResult(response, branch: branch, baseBranch: baseBranch)
            }

            let summary = json["summary"] as? String ?? "Review complete."
            let suggestionsArray = json["suggestions"] as? [[String: Any]] ?? []

            var suggestions: [ReviewSuggestion] = []
            for item in suggestionsArray {
                let filePath = item["filePath"] as? String ?? "unknown"
                let lineRange = item["lineRange"] as? [Int]
                let severityStr = item["severity"] as? String ?? "suggestion"
                let severity = ReviewSeverity(rawValue: severityStr) ?? .suggestion
                let title = item["title"] as? String ?? "Untitled"
                let description = item["description"] as? String ?? ""
                let suggestedChange = item["suggestedChange"] as? String

                suggestions.append(ReviewSuggestion(
                    filePath: filePath,
                    lineRange: lineRange,
                    severity: severity,
                    title: title,
                    description: description,
                    suggestedChange: suggestedChange
                ))
            }

            return CodeReviewResult(
                branch: branch,
                baseBranch: baseBranch,
                suggestions: suggestions,
                summary: summary,
                timestamp: Date()
            )
        } catch {
            return fallbackResult(response, branch: branch, baseBranch: baseBranch)
        }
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

    private func fallbackResult(_ text: String, branch: String, baseBranch: String) -> CodeReviewResult {
        return CodeReviewResult(
            branch: branch,
            baseBranch: baseBranch,
            suggestions: [],
            summary: text.isEmpty ? "Review completed but no structured output was returned." : text,
            timestamp: Date()
        )
    }
}

// MARK: - Shared diff utilities

/// Truncate a unified diff at a file boundary to avoid cutting mid-file.
func truncateDiffAtFileBoundary(_ diff: String, maxLength: Int) -> String {
    guard diff.count > maxLength else { return diff }
    let prefix = String(diff.prefix(maxLength))
    if let lastBoundary = prefix.range(of: "diff --git", options: .backwards),
       lastBoundary.lowerBound > prefix.startIndex {
        return String(prefix[..<lastBoundary.lowerBound])
    }
    return prefix
}
