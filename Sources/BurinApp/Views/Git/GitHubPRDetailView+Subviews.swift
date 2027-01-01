//
//  GitHubPRDetailView+Subviews.swift
//  burin
//

import SwiftUI

// MARK: - PR detail view

struct GitHubPRDetailView: View {
    @ObservedObject var review: PullRequestReview
    @ObservedObject var gitHubService: GitHubService
    let onReviewWithAI: (GitHubPR) -> Void

    @State var selectedTab: PRDetailTab = .files
    @State var reviews: [GitHubReview] = []
    @State var comments: [GitHubReviewComment] = []
    @State var checks: [GitHubCheckRun] = []
    @State var isMonitoringPR = false
    @State var monitorStatus: String?

    // Inline comment draft
    @State var showingCommentDraft = false
    @State var draftCommentPath: String = ""
    @State var draftCommentLine: Int = 0
    @State var draftCommentBody: String = ""
    @State var draftCommentSide: String = "RIGHT"

    var pr: GitHubPR { review.pullRequest }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            prHeader
            Divider()

            reviewersAndChecks
            Divider()

            tabPicker
            Divider()

            if selectedTab == .files {
                filesTab
            } else {
                conversationTab
            }

            Divider()
            reviewBar
        }
        .task { await loadDetail() }
    }

    // MARK: - Header

    private var prHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(pr.state == "open" ? BurinColors.success : BurinColors.accent)

                Text(pr.title)
                    .font(.burin(BurinFontSize.subheadline, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(2)
            }

            HStack(spacing: 4) {
                Text("#\(pr.number)")
                    .font(.burin(BurinFontSize.label, weight: .bold))
                    .foregroundColor(.secondary)

                Text("\(pr.headRef)")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.accent)
                    .lineLimit(1)

                Image(systemName: "arrow.right")
                    .font(.burin(BurinFontSize.micro))
                    .foregroundColor(.secondary)

                Text(pr.baseRef)
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.info)
                    .lineLimit(1)
            }

            if let body = pr.body, !body.isEmpty {
                Text(body)
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .lineLimit(4)
            }

            // Only the version loaded for this view has them.
            if review.files != nil {
                HStack(spacing: 10) {
                    if let additions = pr.additions {
                        Text("+\(additions)")
                            .font(.burin(BurinFontSize.label, weight: .bold))
                            .foregroundColor(BurinColors.diffAddedStrong)
                    }
                    if let deletions = pr.deletions {
                        Text("-\(deletions)")
                            .font(.burin(BurinFontSize.label, weight: .bold))
                            .foregroundColor(BurinColors.diffRemovedStrong)
                    }
                    if let changedFiles = pr.changedFiles {
                        Text("\(changedFiles) files")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .padding(12)
    }

    // MARK: - Reviewers and checks

    private var reviewersAndChecks: some View {
        HStack(spacing: 12) {
            // Reviewers
            if !reviews.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "person.2")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)

                    ForEach(reviews.prefix(4)) { review in
                        reviewBadge(review)
                    }
                }
            }

            Spacer()

            // Checks summary
            if !checks.isEmpty {
                checksIcon
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func reviewBadge(_ review: GitHubReview) -> some View {
        HStack(spacing: 2) {
            Image(systemName: reviewIcon(review.state))
                .font(.burin(BurinFontSize.micro))
                .foregroundColor(reviewColor(review.state))
            Text(review.user.login)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(reviewColor(review.state).opacity(0.1))
        .continuousCornerRadius(BurinCornerRadius.xs)
    }

    private func reviewIcon(_ state: String) -> String {
        switch state {
        case "APPROVED": return "checkmark.circle.fill"
        case "CHANGES_REQUESTED": return "xmark.circle.fill"
        case "COMMENTED": return "bubble.left.fill"
        case "DISMISSED": return "minus.circle.fill"
        default: return "circle"
        }
    }

    private func reviewColor(_ state: String) -> Color {
        switch state {
        case "APPROVED": return BurinColors.success
        case "CHANGES_REQUESTED": return BurinColors.danger
        case "COMMENTED": return BurinColors.info
        case "DISMISSED": return BurinColors.textMuted
        default: return .secondary
        }
    }

    private var checksIcon: some View {
        let passCount = checks.filter { $0.conclusion == "success" }.count
        let failCount = checks.filter { $0.conclusion == "failure" }.count
        let pendingCount = checks.filter { $0.status == "in_progress" || $0.status == "queued" }.count

        return HStack(spacing: 4) {
            if failCount > 0 {
                Image(systemName: "xmark.circle.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.danger)
                Text("\(failCount) failed")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.danger)
            } else if pendingCount > 0 {
                ProgressView()
                    .scaleEffect(0.5)
                Text("\(pendingCount) pending")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.warning)
            } else if passCount > 0 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(BurinColors.success)
                Text("\(passCount) passed")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(BurinColors.success)
            }
        }
    }

    // MARK: - Tab picker

    private var tabPicker: some View {
        HStack(spacing: 0) {
            ForEach(PRDetailTab.allCases, id: \.self) { tab in
                                Button(action: { selectedTab = tab }, label: {
                    Text(tab.rawValue)
                        .font(.burin(BurinFontSize.body, weight: selectedTab == tab ? .semibold : .regular))
                        .foregroundColor(selectedTab == tab ? BurinColors.accent : .secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                })
                .buttonStyle(.plain)
                .background(
                    selectedTab == tab
                        ? BurinColors.accent.opacity(0.1)
                        : Color.clear
                )
            }
            Spacer()
        }
    }

    // MARK: - Files tab

    private var filesTab: some View {
        ScrollView {
            if let error = review.loadingError {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button(L10n.PullRequests.retry) { Task { await loadDetail() } }
                        .font(.burin(BurinFontSize.body))
                }
                .frame(maxWidth: .infinity)
                .padding(20)
            } else if review.files == nil {
                VStack {
                    Spacer()
                    ProgressView()
                        .scaleEffect(0.8)
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 100)
            } else if let files = review.files, files.isEmpty {
                Text("No files changed")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(20)
            } else {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(review.files ?? []) { file in
                        PRFileView(
                            file: file,
                            draftComments: review.comments.filter { $0.path == file.filename },
                            onAddComment: { line, side in
                                draftCommentPath = file.filename
                                draftCommentLine = line
                                draftCommentSide = side
                                draftCommentBody = ""
                                showingCommentDraft = true
                            }
                        )
                    }
                }
                .padding(8)
                .disabled(review.isSending)
            }
        }
        .sheet(isPresented: $showingCommentDraft) {
            inlineCommentSheet
        }
    }

}
