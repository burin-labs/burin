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
        let review = DiffReview(await gitService.reviewDiff("HEAD", at: root))

        if review.diff.isEmpty {
            isReviewing = false
            NotificationManager.shared.addNotification(.info("No working-tree changes to review"))
            return
        }

        reviewProgress = "Reviewing changes..."

        let response = await review.ask("oneshot/pair-review", in: root)
        // A stopped review says nothing more, and a new one may already run.
        guard !Task.isCancelled else { return }
        isReviewing = false
        guard let response else { return }

        reviewResult = [review.note, response].filter { !$0.isEmpty }.joined(separator: "\n\n")
        showReviewPanel = true
    }

}
