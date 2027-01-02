//
//  EditorView+ProjectRoot.swift
//  burin
//
//  Project root change handling for EditorView.
//

import SwiftUI
import BurinCore

extension EditorView {
    // MARK: - Workspace Change

    func beginOpening(_ root: String?) -> UUID? {
        opening = root.map { _ in UUID() }
        return opening
    }

    func finishOpening(_ mine: UUID?) {
        if opening == mine { opening = nil }
    }

    /// Whether the window still wants the project this handler opens.
    func isStill(_ mine: UUID?, _ root: String?) -> Bool {
        opening == mine && fileSystem.workspace?.primary.path == root
    }

    /// Tells the agent when the project is a linked git worktree.
    func detectWorktree(of root: String) async {
        let found = await gitService.detectWorktreeContext(at: root)
        guard fileSystem.workspace?.primary.path == root else { return }
        conversation.worktreeInfo = found.mainRepoPath.map { mainPath in
            WorktreeContext(
                isWorktree: true, mainRepoPath: mainPath, baseBranch: found.baseBranch,
                worktreeBranch: found.worktreeBranch ?? gitService.currentBranch
            )
        }
    }

    // MARK: - PR Panel

    @ViewBuilder
    var prPanelContent: some View {
        if let review = gitHubService.review {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Button(action: { gitHubService.open(nil) }, label: {
                        Image(systemName: "chevron.left")
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    })
                    .buttonStyle(.plain)

                    Text("PR #\(review.pullRequest.number)")
                        .font(.burin(BurinFontSize.body, weight: .medium))
                        .foregroundColor(.primary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()

                GitHubPRDetailView(
                    review: review, gitHubService: gitHubService,
                    conversation: conversation, sessionReadiness: services.sessionReadiness
                ) { pullRequest in
                    if conversation.startReviewWithAITurn(of: pullRequest) { showPRPanel = false }
                }
                .id(ObjectIdentifier(review))
            }
        } else {
            GitHubPRListView(
                gitHubService: gitHubService,
                projectRoot: fileSystem.rootPath
            )
        }
    }

    // MARK: - Review Progress

    var reviewProgressPill: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(codeReviewService.reviewProgress)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") {
                codeReviewService.cancelReview()
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .continuousCornerRadius(BurinCornerRadius.xl)
        .shadow(color: .black.opacity(0.1), radius: 6, y: -2)
        .frame(maxWidth: 320)
        .padding(.bottom, 12)
    }

    var pairReviewProgressPill: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(pairReviewService.reviewProgress)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") {
                pairReviewService.cancelReview()
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .continuousCornerRadius(BurinCornerRadius.xl)
        .shadow(color: .black.opacity(0.1), radius: 6, y: -2)
        .frame(maxWidth: 320)
        .padding(.bottom, 12)
    }
}
