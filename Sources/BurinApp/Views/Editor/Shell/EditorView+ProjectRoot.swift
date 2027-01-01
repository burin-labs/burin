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

    /// Agent mode's counterpart of `handleWorkspaceChanged`. Both are the same
    /// project when only its trust or its folders changed.
    func handleWorkspaceChange(from oldWorkspace: Workspace?, to newWorkspace: Workspace?) async {
        if oldWorkspace?.primary.path != newWorkspace?.primary.path { leaveProjectTabs(of: oldWorkspace) }
        let opening = beginOpening(newWorkspace?.primary.path)
        defer { finishOpening(opening) }
        await configureConversation()
        guard isStill(opening, newWorkspace?.primary.path) else { return }
        configuredConversationRoot = newWorkspace?.primary.path
        guard let workspace = newWorkspace else { return }
        let root = workspace.primary.path
        let trustLevel = WorkspaceTrustStore.effectiveTrustLevel(projectRoot: root)
        gitService.refresh(projectRoot: root)
        projectState.configure(workspace: workspace)
        if trustLevel.allowsProjectCapabilities {
            WorktreeBootstrapService.dispatchFromMainProjectIfNeeded(projectRoot: root)
        }
        await ChatHistoryService.shared.configure(projectRoot: root)
        guard isStill(opening, root),
              ChatHistoryService.shared.projectRoot == root else { return }
        if ChatHistoryService.shared.conversations.isEmpty {
            ChatHistoryService.shared.createConversation()
        }
        RepoScanner.shared.configure(projectRoot: root)
        RepoScanner.shared.scan()

        CoverageService.shared.configure(projectRoot: root)
        recentProjects.recordProject(
            path: root,
            name: workspace.primary.displayName
        )

        // Detect worktree context and propagate to agent
        Task {
            let ctx = await gitService.detectWorktreeContext(at: root)
            guard fileSystem.workspace?.primary.path == root else { return }
            if ctx.isWorktree, let mainPath = ctx.mainRepoPath {
                conversation.worktreeInfo = WorktreeContext(
                    isWorktree: true,
                    mainRepoPath: mainPath,
                    baseBranch: ctx.baseBranch,
                    worktreeBranch: ctx.worktreeBranch ?? gitService.currentBranch
                )
            } else {
                conversation.worktreeInfo = nil
            }
        }
        bringBackProjectTabs(of: root) // for when the user leaves agent mode
        finishProjectBinding(workspace)
        drainPendingSystemIntegrationAction()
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
