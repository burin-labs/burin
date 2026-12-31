//
//  GitStatusView.swift
//  burin
//
//  Compact git status bar component for the bottom status bar
//

import SwiftUI

struct GitStatusView: View {
    @ObservedObject var gitService: GitService
    let onOpenGitSummary: () -> Void
    let onOpenProjectDiff: () -> Void
    let onSwitchWorktree: (String) -> Void
    let onCreateWorktree: () -> Void
    let onManageWorktrees: () -> Void

    var body: some View {
        if gitService.isGitRepo {
            HStack(spacing: 6) {
                Menu {
                    Button(L10n.GitStatus.commitChanges) {
                        onOpenGitSummary()
                    }
                    Button(L10n.GitStatus.viewProjectDiff) {
                        onOpenProjectDiff()
                    }
                    worktreeMenuSection
                } label: {
                    HStack(spacing: 3) {
                        if gitService.worktreeContext.isWorktree {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.burin(BurinFontSize.label))
                                .foregroundColor(BurinColors.info)
                        } else {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.burin(BurinFontSize.label))
                        }
                        Text(branchDisplayText)
                            .font(.burin(BurinFontSize.body))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(BurinColors.surfaceChrome)
                    .clipShape(RoundedRectangle(cornerRadius: BurinCornerRadius.sm, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .plainButtonHover()
                .help(worktreeHelpText)
                .accessibilityLabel(accessibilityBranchLabel)
                .accessibilityHint(worktreeAccessibilityHint)

                if !gitService.changedFiles.isEmpty {
                    Divider()
                        .frame(height: 12)

                    Button(action: onOpenProjectDiff) {
                        Text(L10n.GitStatus.changedFiles(gitService.changedFiles.count))
                            .font(.burin(BurinFontSize.label))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .plainButtonHover()
                    .help(L10n.GitStatus.viewProjectDiff)
                    .accessibilityLabel(L10n.GitStatus.changedFiles(gitService.changedFiles.count))
                    .accessibilityHint(L10n.GitStatus.openProjectDiffHint)
                }

                if gitService.aheadBehind.ahead > 0 || gitService.aheadBehind.behind > 0 {
                    Divider()
                        .frame(height: 12)

                    // Ahead indicator
                    if gitService.aheadBehind.ahead > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.up")
                                .font(.burin(BurinFontSize.caption))
                            Text("\(gitService.aheadBehind.ahead)")
                                .font(.burin(BurinFontSize.label))
                        }
                        .foregroundColor(BurinColors.success)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(L10n.GitStatus.ahead(gitService.aheadBehind.ahead))
                    }

                    // Behind indicator
                    if gitService.aheadBehind.behind > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "arrow.down")
                                .font(.burin(BurinFontSize.caption))
                            Text("\(gitService.aheadBehind.behind)")
                                .font(.burin(BurinFontSize.label))
                        }
                        .foregroundColor(BurinColors.warning)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(L10n.GitStatus.behind(gitService.aheadBehind.behind))
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
        }
    }

    private var accessibilityBranchLabel: String {
        let ctx = gitService.worktreeContext
        if ctx.isWorktree, let base = ctx.baseBranch {
            return L10n.GitStatus.branchFrom(gitService.currentBranch, base: base)
        }
        return L10n.GitStatus.branch(gitService.currentBranch)
    }

    private var branchDisplayText: String {
        let ctx = gitService.worktreeContext
        if ctx.isWorktree, let base = ctx.baseBranch {
            return "\(gitService.currentBranch) (from \(base))"
        }
        return gitService.currentBranch
    }

    @ViewBuilder
    private var worktreeMenuSection: some View {
        if WorktreePickerModel.shouldShowPicker(for: gitService.worktrees) {
            Divider()
            Section(L10n.Worktrees.title) {
                ForEach(WorktreePickerModel.options(from: gitService.worktrees)) { option in
                    Button {
                        onSwitchWorktree(option.path)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.title)
                                Text(option.subtitle)
                                    .font(.caption)
                            }
                        } icon: {
                            Image(systemName: option.isCurrent ? "checkmark" : "arrow.triangle.branch")
                        }
                    }
                    .disabled(option.isCurrent)
                }
            }
        }
        Divider()
        Button {
            onCreateWorktree()
        } label: {
            Label(L10n.Worktrees.create, systemImage: "plus")
        }
        Button {
            onManageWorktrees()
        } label: {
            Label(L10n.GitStatus.manageWorktrees, systemImage: "folder.badge.gearshape")
        }
    }

    private var worktreeHelpText: String {
        WorktreePickerModel.shouldShowPicker(for: gitService.worktrees)
            ? L10n.Worktrees.switchWorktreesOrGitActions
            : L10n.GitStatus.openGitActions(gitService.currentBranch)
    }

    private var worktreeAccessibilityHint: String {
        WorktreePickerModel.shouldShowPicker(for: gitService.worktrees)
            ? L10n.Worktrees.chooseWorktreeAccessibilityHint
            : L10n.GitStatus.openBranchActions
    }
}
