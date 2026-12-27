//
//  DelegatedTaskReviewModel.swift
//  burin
//
//  View model for the delegated-task review/apply/merge surface. Loads the
//  review state for a worker branch (commits, file changes, diffs) and exposes
//  apply/cherry-pick/patch-export/open-PR actions.
//

import BurinCore
import Foundation
import SwiftUI

@MainActor
final class DelegatedTaskReviewModel: ObservableObject {

    // MARK: - Identity

    let task: HarnDelegatedTask
    let parentProjectRoot: String

    var workerBranch: String? { task.execution?.branch }
    var baseRef: String? { task.execution?.baseRef }
    var sourceRepoPath: String { task.execution?.worktreePath ?? task.execution?.repoPath ?? parentProjectRoot }
    var targetRepoPath: String { task.execution?.repoPath ?? parentProjectRoot }

    // MARK: - Tabs

    enum Tab: String, CaseIterable, Identifiable {
        case files
        case commits
        case artifacts

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .files: return "doc.on.doc"
            case .commits: return "list.bullet.rectangle"
            case .artifacts: return "paperclip"
            }
        }

        var title: String {
            switch self {
            case .files: return L10n.DelegatedReview.tabFiles
            case .commits: return L10n.DelegatedReview.tabCommits
            case .artifacts: return L10n.DelegatedReview.tabArtifacts
            }
        }
    }

    // MARK: - Published state

    @Published var selectedTab: Tab = .files

    @Published private(set) var commits: [ReviewCommit] = []
    @Published private(set) var changedFiles: [GitFileChange] = []
    @Published var selectedFile: GitFileChange?
    @Published private(set) var fileDiffs: [String: [DiffHunk]] = [:]
    /// Why a file's diff could not be read, keyed by path.
    @Published private(set) var diffErrors: [String: String] = [:]
    @Published private(set) var summary: ReviewSummary = .empty
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?

    @Published var strategy: ApplyStrategy = .squashMerge
    @Published var commitMessage: String = ""
    @Published var prTitle: String = ""
    @Published var prBody: String = ""
    @Published var prDraft: Bool = false

    @Published private(set) var actionInProgress: ActionKind?
    @Published var actionResult: ActionResult?

    enum ActionKind: Equatable {
        case apply(ApplyStrategy)
        case exportPatch
        case openPullRequest
        case refresh
    }

    enum ActionResult: Equatable {
        case success(message: String, link: ReviewActionLink?)
        case failure(message: String)
    }

    struct ReviewActionLink: Equatable {
        let title: String
        let url: URL
        let revealsInFinder: Bool
    }

    // MARK: - Dependencies

    private let gitService: GitService

    // MARK: - Init

    init(task: HarnDelegatedTask, parentProjectRoot: String, gitService: GitService? = nil) {
        self.task = task
        self.parentProjectRoot = parentProjectRoot
        self.gitService = gitService ?? GitService()
    }

    // MARK: - Load

    /// Load commits, changed files, and an initial diff for the first file.
    func load() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }

        guard
            let branch = workerBranch?.trimmedNonEmpty,
            let base = baseRef?.trimmedNonEmpty,
            FileManager.default.fileExists(atPath: sourceRepoPath)
        else {
            showLoadFailure(missingMetadataMessage())
            return
        }

        async let commitsTask = gitService.reviewCommits(at: sourceRepoPath, baseRef: base, headRef: branch)
        async let filesTask = gitService.reviewChangedFiles(at: sourceRepoPath, baseRef: base, headRef: branch)
        async let summaryTask = gitService.reviewSummary(at: sourceRepoPath, baseRef: base, headRef: branch)

        do {
            (commits, changedFiles, summary) = try await (commitsTask, filesTask, summaryTask)
        } catch {
            showLoadFailure(error.localizedDescription)
            return
        }

        if commitMessage.isEmpty {
            commitMessage = await gitService.suggestedCommitMessage(
                at: sourceRepoPath,
                baseRef: base,
                headRef: branch,
                taskDescription: task.task.trimmedNonEmpty
            )
        }
        if prTitle.isEmpty {
            prTitle = task.task.trimmedNonEmpty ?? commitMessage
        }
        if prBody.isEmpty {
            prBody = defaultPullRequestBody()
        }

        if selectedFile == nil, let first = changedFiles.first {
            await selectFile(first)
        }
    }

    private func showLoadFailure(_ message: String) {
        commits = []
        changedFiles = []
        summary = .empty
        selectedFile = nil
        loadError = message
    }

    func refresh() async {
        actionInProgress = .refresh
        defer { actionInProgress = nil }
        fileDiffs.removeAll()
        diffErrors.removeAll()
        await load()
    }

    // MARK: - Diff selection

    func selectFile(_ file: GitFileChange) async {
        selectedFile = file
        await loadDiff(for: file)
    }

    private func loadDiff(for file: GitFileChange) async {
        if fileDiffs[file.path] != nil { return }
        guard let branch = workerBranch?.trimmedNonEmpty, let base = baseRef?.trimmedNonEmpty else { return }
        diffErrors[file.path] = nil
        do {
            fileDiffs[file.path] = try await gitService.reviewDiff(
                at: sourceRepoPath, baseRef: base, headRef: branch, file: file.path
            )
        } catch {
            diffErrors[file.path] = error.localizedDescription
        }
    }

    // MARK: - Actions

    /// Apply the worker branch onto `targetRepoPath` using the chosen strategy.
    func apply() async {
        guard let branch = workerBranch?.trimmedNonEmpty, let base = baseRef?.trimmedNonEmpty else {
            actionResult = .failure(message: missingMetadataMessage())
            return
        }
        actionInProgress = .apply(strategy)
        defer { actionInProgress = nil }

        do {
            try await gitService.applyDelegatedWork(
                targetRepoPath: targetRepoPath,
                sourceBranch: branch,
                baseRef: base,
                strategy: strategy,
                message: commitMessage
            )
            actionResult = .success(
                message: L10n.DelegatedReview.applySuccess(strategy.displayName, branch),
                link: nil
            )
        } catch {
            actionResult = .failure(message: error.localizedDescription)
        }
    }

    /// Export the commits as `.patch` files into the user's Downloads folder.
    func exportPatch() async {
        guard let branch = workerBranch?.trimmedNonEmpty, let base = baseRef?.trimmedNonEmpty else {
            actionResult = .failure(message: missingMetadataMessage())
            return
        }
        actionInProgress = .exportPatch
        defer { actionInProgress = nil }

        let outputDir = patchExportDirectory(for: branch)
        do {
            let files = try await gitService.exportPatch(
                sourceRepoPath: sourceRepoPath,
                baseRef: base,
                headRef: branch,
                outputDirectory: outputDir
            )
            let url = URL(fileURLWithPath: outputDir)
            actionResult = .success(
                message: L10n.DelegatedReview.exportSuccess(files.count, outputDir),
                link: ReviewActionLink(
                    title: L10n.DelegatedReview.revealInFinder,
                    url: url,
                    revealsInFinder: true
                )
            )
        } catch {
            actionResult = .failure(message: error.localizedDescription)
        }
    }

    /// Push the worker branch and open a pull request via `gh`. Runs
    /// the review_captain self-review preflight first when the project
    /// has a `.burin/review-bot.toml` enabling it; blocking findings
    /// surface as a failure so the user can address them before the
    /// branch is pushed.
    func openPullRequest() async {
        guard
            let branch = workerBranch?.trimmedNonEmpty,
            let base = baseRef?.trimmedNonEmpty
        else {
            actionResult = .failure(message: missingMetadataMessage())
            return
        }
        let title = prTitle.trimmedNonEmpty ?? branch
        actionInProgress = .openPullRequest
        defer { actionInProgress = nil }

        let preflight = ReviewBotPreflight(projectRoot: parentProjectRoot)
        let preflightSource = sourceRepoPath
        let baseRefValue = base
        let branchRefValue = branch
        let gitForReview = gitService

        let selfReview: (PullRequestRequest) async throws -> ReviewBotPreflightOutcome? = { request in
            let diff = try await gitForReview.diffText(
                at: preflightSource,
                baseRef: baseRefValue,
                headRef: branchRefValue
            )
            let changed = try await gitForReview.reviewChangedFiles(
                at: preflightSource,
                baseRef: baseRefValue,
                headRef: branchRefValue
            ).map(\.path)
            let payload = ReviewBotPreflightRequest(
                repo: request.sourceRepoPath,
                prNumber: 0,
                headSha: branchRefValue,
                baseSha: baseRefValue,
                diff: diff,
                changedFiles: changed
            )
            return await preflight.run(payload)
        }

        do {
            let result = try await gitService.openPullRequest(
                request: PullRequestRequest(
                    sourceRepoPath: sourceRepoPath,
                    sourceBranch: branch,
                    baseBranch: base,
                    title: title,
                    body: prBody,
                    draft: prDraft
                ),
                selfReview: selfReview
            )
            if let urlString = result.url, let url = URL(string: urlString) {
                actionResult = .success(
                    message: L10n.DelegatedReview.prSuccess,
                    link: ReviewActionLink(
                        title: L10n.DelegatedReview.openPRLink,
                        url: url,
                        revealsInFinder: false
                    )
                )
            } else {
                actionResult = .success(message: L10n.DelegatedReview.prSuccess, link: nil)
            }
        } catch {
            actionResult = .failure(message: error.localizedDescription)
        }
    }

    func dismissActionResult() {
        actionResult = nil
    }

    // MARK: - Derived metadata

    var hasUnreviewableMetadata: Bool {
        workerBranch?.trimmedNonEmpty == nil || baseRef?.trimmedNonEmpty == nil
    }

    var artifacts: [HarnDelegatedTaskArtifact] { task.artifacts }

    var summaryStatLine: String {
        L10n.DelegatedReview.summaryStats(
            summary.filesChanged,
            summary.insertions,
            summary.deletions
        )
    }

    // MARK: - Private

    private func missingMetadataMessage() -> String {
        L10n.DelegatedReview.errorMissingMetadata
    }

    private func patchExportDirectory(for branch: String) -> String {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let safeBranch = branch.replacingOccurrences(of: "/", with: "-")
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let folder = downloads
            .appendingPathComponent("burin-patches")
            .appendingPathComponent("\(safeBranch)-\(stamp)")
        return folder.path
    }

    private func defaultPullRequestBody() -> String {
        var lines: [String] = []
        if let body = task.task.trimmedNonEmpty {
            lines.append(body)
            lines.append("")
        }
        if let runPath = task.runPath {
            lines.append("Worker run log: \(runPath)")
        }
        if !task.artifacts.isEmpty {
            lines.append("")
            lines.append("Artifacts:")
            for artifact in task.artifacts.prefix(20) {
                if let path = artifact.path {
                    lines.append("- \(artifact.title) (\(artifact.kind)): \(path)")
                } else {
                    lines.append("- \(artifact.title) (\(artifact.kind))")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}
