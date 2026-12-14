//
//  GitCommitView+Actions.swift
//  burin
//

import BurinCore
import SwiftUI

// MARK: - GitCommitView Actions

extension GitCommitView {

    func loadData() {
        isLoading = true
        Task {
            branchName = gitService.currentBranch
            fileChanges = await gitService.getChangedFiles()
            await loadAuthorship()
            isLoading = false
        }
    }

    /// Load the persisted author mode and resolve the chain principals
    /// that drive the byline.
    func loadAuthorship() async {
        let config = AuthorModeConfigStore.load(projectRoot: gitService.projectRoot)
        authorMode = config.mode
        authorPrincipals = await gitService.authorChain(config: config).principals
    }

    /// Persist the chosen author mode for this repo. Best-effort: a write
    /// failure leaves the in-memory choice intact for this commit.
    func persistAuthorMode(_ mode: AuthorMode) {
        guard let root = gitService.projectRoot else { return }
        let config = AuthorModeConfigStore.load(projectRoot: root).with(mode: mode)
        try? AuthorModeConfigStore.save(config, projectRoot: root)
    }

    func loadDiff(for change: GitFileChange) {
        Task {
            diffText = await gitService.diff(for: change.path, staged: change.isStaged)
            if diffText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // For untracked files, show the file content
                if change.status == .untracked, let root = gitService.projectRoot {
                    let fullPath = (root as NSString).appendingPathComponent(change.path)
                    if let content = try? String(contentsOfFile: fullPath, encoding: .utf8) {
                        diffText = "+ (new file)\n\n" + content
                    } else {
                        diffText = "(binary or unreadable file)"
                    }
                } else {
                    diffText = "(no diff available)"
                }
            }
        }
    }

    func stageFile(_ path: String) {
        Task {
            do {
                try await gitService.stage(files: [path])
                fileChanges = await gitService.getChangedFiles()
            } catch {
                NotificationManager.shared.addNotification(.error("Stage failed", detail: error.localizedDescription))
            }
        }
    }

    func unstageFile(_ path: String) {
        Task {
            do {
                try await gitService.unstage(files: [path])
                fileChanges = await gitService.getChangedFiles()
            } catch {
                NotificationManager.shared.addNotification(.error("Unstage failed", detail: error.localizedDescription))
            }
        }
    }

    func stageAll() {
        Task {
            do {
                try await gitService.stageAll()
                fileChanges = await gitService.getChangedFiles()
            } catch {
                NotificationManager.shared.addNotification(.error("Stage all failed", detail: error.localizedDescription))
            }
        }
    }

    func unstageAll() {
        let stagedFiles = fileChanges.filter { $0.isStaged }.map { $0.path }
        guard !stagedFiles.isEmpty else { return }
        Task {
            do {
                try await gitService.unstage(files: stagedFiles)
                fileChanges = await gitService.getChangedFiles()
            } catch {
                NotificationManager.shared.addNotification(.error("Unstage all failed", detail: error.localizedDescription))
            }
        }
    }

    func performCommit() {
        let message = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }

        Task {
            do {
                let plan = await gitService.planDisclosedCommit(message: message, mode: authorMode)
                try await gitService.commit(message: plan.message, author: plan.authorOverride)
                if let root = gitService.projectRoot {
                    gitService.refresh(projectRoot: root)
                }
                NotificationManager.shared.addNotification(.success("Committed successfully"))
                dismiss()
            } catch {
                NotificationManager.shared.addNotification(.error("Commit failed", detail: error.localizedDescription))
            }
        }
    }

    func performCommitAndPush() {
        let message = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }

        isPushing = true
        Task {
            do {
                let plan = await gitService.planDisclosedCommit(message: message, mode: authorMode)
                try await gitService.commit(message: plan.message, author: plan.authorOverride)
                try await gitService.push()
                if let root = gitService.projectRoot {
                    gitService.refresh(projectRoot: root)
                }
                NotificationManager.shared.addNotification(.success("Committed and pushed successfully"))
                isPushing = false
                dismiss()
            } catch {
                isPushing = false
                NotificationManager.shared.addNotification(.error("Commit & Push failed", detail: error.localizedDescription))
            }
        }
    }
}
