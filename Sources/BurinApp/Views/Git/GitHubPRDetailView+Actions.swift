//
//  GitHubPRDetailView+Actions.swift
//  burin
//

import SwiftUI
import BurinCore

// MARK: - GitHubPRDetailView Conversation & Actions

extension GitHubPRDetailView {

    // MARK: - Conversation tab

    var conversationTab: some View {
        ScrollView {
            if comments.isEmpty && reviews.isEmpty {
                Text("No conversation yet")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(20)
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    // Reviews
                    ForEach(reviews) { review in
                        ReviewEntryView(review: review)
                    }

                    // Comments grouped by path
                    let grouped = Dictionary(grouping: comments) { $0.path ?? "general" }
                    ForEach(Array(grouped.keys.sorted()), id: \.self) { path in
                        if let pathComments = grouped[path] {
                            commentGroup(path: path, comments: pathComments)
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    func commentGroup(path: String, comments: [GitHubReviewComment]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "doc.text")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.warning)
                Text(path)
                    .font(.burin(BurinFontSize.label, weight: .medium))
                    .foregroundColor(.primary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(BurinColors.sectionBackground)
            .continuousCornerRadius(BurinCornerRadius.sm)

            ForEach(comments) { comment in
                CommentView(
                    comment: comment,
                    isReplying: review.replyingTo == comment.id,
                    replyBody: Binding { review.replies[comment.id] ?? "" } set: { review.replies[comment.id] = $0 },
                    onReplyTap: { review.replyingTo = comment.id },
                    onSubmitReply: {
                        Task {
                            if await gitHubService.reply(to: comment.id, in: review) {
                                self.comments = await gitHubService.fetchPRComments(of: pr)
                            }
                        }
                    },
                    onCancelReply: {
                        review.replyingTo = nil
                        review.replies[comment.id] = nil
                    }
                )
                .disabled(review.isSending)
            }
        }
        .padding(6)
        .background(Color(.controlBackgroundColor).opacity(0.3))
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    // MARK: - Review bar

    var reviewBar: some View {
        VStack(spacing: 6) {
            if !review.comments.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.accent)
                    Text("Pending comments: \(review.comments.count)")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.accent)
                    Spacer()
                    Button("Clear") {
                        review.comments.removeAll()
                    }
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.danger)
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .disabled(review.isSending)
                }
            }
            if review.commentsMayHaveMoved {
                reviewNotice(L10n.PullRequests.commentsMayHaveMoved, color: BurinColors.warning)
            }
            if review.missingFiles > 0 {
                reviewNotice(L10n.PullRequests.filesMissing(review.missingFiles), color: BurinColors.warning)
            }
            if let error = review.sendingError {
                reviewNotice(error, color: BurinColors.danger)
            }

            reviewBarInputRow
        }
        .padding(10)
    }

    private func reviewNotice(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(color)
            .lineLimit(4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var reviewBarInputRow: some View {
        HStack(spacing: 6) {
            TextField("Review summary...", text: $review.body)
                .textFieldStyle(.burin)
                .font(.burin(BurinFontSize.body))
                .disabled(review.isSending)

            Button(action: startPRMonitor) {
                HStack(spacing: 3) {
                    if isMonitoringPR {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.55)
                    } else {
                        Image(systemName: "radar")
                            .font(.burin(BurinFontSize.caption))
                    }
                    Text("Monitor")
                        .font(.burin(BurinFontSize.label, weight: .medium))
                }
                .foregroundColor(BurinColors.accent)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(BurinColors.accent.opacity(0.1))
                .continuousCornerRadius(BurinCornerRadius.base)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help("Monitor this PR for failed checks or merge conflicts")
            .disabled(isMonitoringPR || gitHubService.projectRoot == nil)

            ReviewWithAIButton(
                conversation: conversation, runtimeState: conversation.runtimeState, readiness: sessionReadiness
            ) { onReviewWithAI(pr) }

            Menu {
                Button("Comment") {
                    submitReview(event: .comment)
                }
                Button("Approve") {
                    submitReview(event: .approve)
                }
                .disabled(!review.canSubmit(.approve))
                Button("Request changes") {
                    submitReview(event: .requestChanges)
                }
            } label: {
                HStack(spacing: 3) {
                    Text("Submit")
                        .font(.burin(BurinFontSize.label, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.burin(BurinFontSize.micro))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(BurinColors.accent)
                .continuousCornerRadius(BurinCornerRadius.base)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 80)
            .disabled(!review.canSubmit)
        }
        .overlay(alignment: .topLeading) {
            if let monitorStatus {
                Text(monitorStatus)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
                    .offset(y: -18)
            }
        }
    }

    // MARK: - Inline comment sheet

    var inlineCommentSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add comment")
                .font(.burin(BurinFontSize.subheadline, weight: .semibold))

            HStack(spacing: 4) {
                Text(review.unfinishedComment?.path ?? "")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Text("line \(review.unfinishedComment?.line ?? 0)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent)
            }

            TextEditor(text: Binding { review.unfinishedComment?.body ?? "" } set: { review.unfinishedComment?.body = $0 })
                .font(.burin(BurinFontSize.body))
                .frame(minHeight: 60, maxHeight: 120)
                .overlay(
                    RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                        .stroke(BurinColors.accent.opacity(0.15), lineWidth: 1)
                )
                .continuousCornerRadius(BurinCornerRadius.md)

            HStack {
                Spacer()
                Button("Cancel") {
                    review.unfinishedComment = nil
                    showingCommentDraft = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Add") {
                    if let comment = review.unfinishedComment { review.comments.append(comment) }
                    review.unfinishedComment = nil
                    showingCommentDraft = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(review.unfinishedComment?.body.isEmpty != false)
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    // MARK: - Actions

    func loadDetail() async {
        await gitHubService.load(review)
        guard review.files != nil else { return }
        async let reviewsResult = gitHubService.fetchPRReviews(of: pr)
        async let commentsResult = gitHubService.fetchPRComments(of: pr)
        async let checksResult = gitHubService.fetchPRChecks(of: pr)
        reviews = await reviewsResult
        comments = await commentsResult
        checks = await checksResult
    }

    func submitReview(event: ReviewEvent) {
        Task {
            if await gitHubService.submit(review, as: event) {
                reviews = await gitHubService.fetchPRReviews(of: pr)
            }
        }
    }

    func startPRMonitor() {
        guard let projectRoot = gitHubService.projectRoot else {
            monitorStatus = "No GitHub repository detected."
            return
        }

        isMonitoringPR = true
        monitorStatus = "Starting PR monitor..."

        Task {
            let result = await PRMonitorPipelineInvocation.run(
                projectRoot: projectRoot,
                repository: pr.repository,
                prNumber: pr.number
            )
            switch result {
            case .succeeded(let summary):
                monitorStatus = summary
            case .blocked(let summary):
                monitorStatus = "Blocked: \(summary)"
            case .failed(let message):
                monitorStatus = "PR monitor failed: \(message)"
            }
            isMonitoringPR = false
        }
    }
}

/// Hands the pull request to the agent for an advisory code review.
private struct ReviewWithAIButton: View {
    @ObservedObject var conversation: ConversationManager
    @ObservedObject var runtimeState: ConversationRuntimeState
    @ObservedObject var readiness: BurinSessionReadiness
    let action: () -> Void

    var body: some View {
        let obstacle = conversation.reviewWithAIObstacle(readiness.report)
        Button(action: action, label: {
            HStack(spacing: 3) {
                Image(systemName: "sparkles")
                    .font(.burin(BurinFontSize.caption))
                Text("AI")
                    .font(.burin(BurinFontSize.label, weight: .medium))
            }
            .foregroundColor(BurinColors.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(BurinColors.accent.opacity(0.1))
            .continuousCornerRadius(BurinCornerRadius.base)
        })
        .buttonStyle(.plain)
        .plainButtonHover()
        .help(obstacle ?? "Review with AI")
        .accessibilityLabel("Review with AI")
        .disabled(obstacle != nil)
    }
}
