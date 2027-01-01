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

    func select(_ change: GitFileChange) {
        selection = GitCommitSelection(change)
        loadDiff(for: change)
    }

    /// Staging moves a file to the other list; keep it selected and show that side's diff.
    func followSelection(into changes: [GitFileChange]) {
        guard let selection else { return }
        let next = selection.following(changes)
        if let next, let change = changes.first(where: { GitCommitSelection($0) == next }) {
            select(change)
        } else {
            self.selection = nil
            diffText = ""
        }
    }

    func loadDiff(for change: GitFileChange) {
        Task {
            var text = await gitService.diff(for: change.path, staged: change.isStaged)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // For untracked files, show the file content
                if change.status == .untracked, let root = gitService.projectRoot {
                    let fullPath = (root as NSString).appendingPathComponent(change.path)
                    if let content = try? String(contentsOfFile: fullPath, encoding: .utf8) {
                        text = "+ (new file)\n\n" + content
                    } else {
                        text = "(binary or unreadable file)"
                    }
                } else {
                    text = "(no diff available)"
                }
            }
            // A slower diff for an earlier click must not replace the current one.
            guard selection == GitCommitSelection(change) else { return }
            diffText = text
        }
    }

    func stageFile(_ path: String) {
        failure = nil
        Task {
            do {
                try await gitService.stage(files: [path])
                fileChanges = await gitService.getChangedFiles()
            } catch {
                show(String(localized: "Stage failed"), error)
            }
        }
    }

    func unstageFile(_ path: String) {
        failure = nil
        Task {
            do {
                try await gitService.unstage(files: [path])
                fileChanges = await gitService.getChangedFiles()
            } catch {
                show(String(localized: "Unstage failed"), error)
            }
        }
    }

    func stageAll() {
        failure = nil
        Task {
            do {
                try await gitService.stageAll()
                fileChanges = await gitService.getChangedFiles()
            } catch {
                show(String(localized: "Stage failed"), error)
            }
        }
    }

    func unstageAll() {
        let stagedFiles = fileChanges.filter { $0.isStaged }.map { $0.path }
        guard !stagedFiles.isEmpty else { return }
        failure = nil
        Task {
            do {
                try await gitService.unstage(files: stagedFiles)
                fileChanges = await gitService.getChangedFiles()
            } catch {
                show(String(localized: "Unstage failed"), error)
            }
        }
    }

    func commit(thenPush: Bool) {
        let message = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }

        failure = nil
        isPushing = thenPush
        Task {
            defer { isPushing = false }
            do {
                let plan = await gitService.planDisclosedCommit(message: message, mode: authorMode)
                try await gitService.commit(message: plan.message, author: plan.authorOverride)
            } catch {
                return show(String(localized: "Commit failed"), error)
            }
            defer { if let root = gitService.projectRoot { gitService.refresh(projectRoot: root) } }
            if thenPush {
                do {
                    try await gitService.push()
                    NotificationManager.shared.addNotification(.success("Committed and pushed successfully"))
                } catch {
                    commitMessage = ""
                    loadData()
                    return show(String(localized: "Committed, but the push failed"), error)
                }
            }
            dismiss()
        }
    }

    private func show(_ title: String, _ error: Error) {
        let reason = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        failure = "\(title)\n\(reason)"
        BurinAccessibilityAnnouncementCenter.announce("\(title). \(reason)")
    }
}
