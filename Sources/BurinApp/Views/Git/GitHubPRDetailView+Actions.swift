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
                    isReplying: replyingToCommentId == comment.id,
                    replyBody: replyingToCommentId == comment.id ? $replyBody : .constant(""),
                    onReplyTap: {
                        replyingToCommentId = comment.id
                        replyBody = ""
                    },
                    onSubmitReply: {
                        Task {
                            let success = await gitHubService.replyToComment(
                                prNumber: pr.number,
                                commentId: comment.id,
                                body: replyBody
                            )
                            if success {
                                replyingToCommentId = nil
                                replyBody = ""
                                self.comments = await gitHubService.fetchPRComments(number: pr.number)
                            }
                        }
                    },
                    onCancelReply: {
                        replyingToCommentId = nil
                        replyBody = ""
                    }
                )
            }
        }
        .padding(6)
        .background(Color(.controlBackgroundColor).opacity(0.3))
        .continuousCornerRadius(BurinCornerRadius.md)
    }

    // MARK: - Review bar

    var reviewBar: some View {
        VStack(spacing: 6) {
            if !draftComments.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.burin(BurinFontSize.caption))
                        .foregroundColor(BurinColors.accent)
                    Text("Pending comments: \(draftComments.count)")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(BurinColors.accent)
                    Spacer()
                    Button("Clear") {
                        draftComments.removeAll()
                    }
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.danger)
                    .buttonStyle(.plain)
                    .plainButtonHover()
                }
            }

            reviewBarInputRow
        }
        .padding(10)
    }

    var reviewBarInputRow: some View {
        HStack(spacing: 6) {
            TextField("Review summary...", text: $reviewBody)
                .textFieldStyle(.burin)
                .font(.burin(BurinFontSize.body))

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
            .disabled(isMonitoringPR || gitHubService.projectRoot == nil || gitHubService.repositoryFullName == nil)

            // Hand the PR off to the agent for an advisory code review.
            Button(action: {
                NotificationCenter.default.post(
                    name: .reviewWithAI,
                    object: nil,
                    userInfo: ["prNumber": pr.number]
                )
            }, label: {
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
            .help("Review with AI")
            .accessibilityLabel("Review with AI")

            Menu {
                Button("Comment") {
                    submitReview(event: .comment)
                }
                Button("Approve") {
                    submitReview(event: .approve)
                }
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
                Text(draftCommentPath)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                Text("line \(draftCommentLine)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent)
            }

            TextEditor(text: $draftCommentBody)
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
                    showingCommentDraft = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Add") {
                    if !draftCommentBody.isEmpty {
                        draftComments.append(DraftReviewComment(
                            path: draftCommentPath,
                            line: draftCommentLine,
                            body: draftCommentBody,
                            side: draftCommentSide
                        ))
                    }
                    showingCommentDraft = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draftCommentBody.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    // MARK: - Actions

    func loadDetail() {
        isLoadingDetail = true
        Task {
            async let detailResult = gitHubService.fetchPRDetail(number: pr.number)
            async let filesResult = gitHubService.fetchPRFiles(number: pr.number)
            async let reviewsResult = gitHubService.fetchPRReviews(number: pr.number)
            async let commentsResult = gitHubService.fetchPRComments(number: pr.number)

            detailedPR = await detailResult
            files = await filesResult
            reviews = await reviewsResult
            comments = await commentsResult

            // Fetch checks using the PR head commit SHA
            checks = await gitHubService.fetchPRChecks(number: pr.number, sha: pr.headSha)

            isLoadingDetail = false
        }
    }

    func submitReview(event: ReviewEvent) {
        Task {
            let success = await gitHubService.submitReview(
                prNumber: pr.number,
                body: reviewBody,
                event: event,
                comments: draftComments
            )
            if success {
                reviewBody = ""
                draftComments.removeAll()
                reviews = await gitHubService.fetchPRReviews(number: pr.number)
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
                repository: gitHubService.repositoryFullName ?? "",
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
