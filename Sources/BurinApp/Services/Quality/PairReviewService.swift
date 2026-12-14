//
//  PairReviewService.swift
//  burin
//
//  Orchestrates pair-programming review of working-tree changes.
//  Runs an isolated single-turn LLM call (no agent loop) to review
//  the current diff (staged + unstaged) against HEAD.
//

import BurinCore
import Foundation

@MainActor
class PairReviewService: ObservableObject {
    @Published var isReviewing = false
    @Published var reviewResult: String?
    @Published var reviewProgress = "Preparing review..."
    @Published var showReviewPanel = false

    private var reviewTask: Task<Void, Never>?

    // MARK: - Public API

    func startReview(gitService: GitService) {
        guard !isReviewing else { return }

        guard gitService.projectRoot != nil else {
            NotificationManager.shared.addNotification(.info("No project root detected"))
            return
        }

        isReviewing = true
        reviewProgress = "Preparing review..."

        reviewTask = Task {
            await performReview(gitService: gitService)
        }
    }

    func cancelReview() {
        reviewTask?.cancel()
        reviewTask = nil
        isReviewing = false
    }

    // MARK: - Review logic

    private func performReview(gitService: GitService) async {
        guard let root = gitService.projectRoot else {
            isReviewing = false
            return
        }

        reviewProgress = "Computing diff..."
        var diff = await gitService.runGit(["diff", "HEAD"], at: root)

        if diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            isReviewing = false
            NotificationManager.shared.addNotification(.info("No working-tree changes to review"))
            return
        }

        if diff.count > 50_000 {
            diff = truncateDiffAtFileBoundary(diff, maxLength: 50_000)
        }

        reviewProgress = "Reviewing changes..."

        let runner = LightweightPipelineRunner(
            projectRoot: root,
            extraEnvironment: await HarnLLMEnvironment.build()
        )
        let response = try? await runner.run(
            pipeline: "oneshot/pair-review",
            input: .dict(["diff": .string(diff)])
        )

        guard !Task.isCancelled, let response else {
            isReviewing = false
            return
        }

        reviewResult = response.isEmpty ? "No feedback — changes look good." : response
        isReviewing = false
        showReviewPanel = true
    }

}
