//
//  GitService+Review.swift
//  burin
//
//  Review/apply/merge git operations for delegated work. Lets the user inspect
//  commits and changed files on a worker branch and apply them to the main repo
//  via squash merge, merge commit, cherry-pick, patch export, or pull request.
//

import Foundation
import BurinCore

// MARK: - Review primitives

struct ReviewCommit: Identifiable, Equatable {
    let sha: String
    let shortSha: String
    let subject: String
    let author: String
    let date: String

    var id: String { sha }
}

struct PullRequestRequest: Equatable {
    let sourceRepoPath: String
    let sourceBranch: String
    let baseBranch: String
    let title: String
    let body: String?
    let draft: Bool
}

/// Result returned by `openPullRequest`. Carries the URL on success
/// alongside the optional review-bot outcome so callers can render the
/// findings (or surface a "blocked" toast) without a second roundtrip.
struct OpenPullRequestResult: Equatable {
    let url: String?
    let reviewOutcome: ReviewBotPreflightOutcome?

    static let empty = OpenPullRequestResult(url: nil, reviewOutcome: nil)
}

enum ApplyStrategy: String, CaseIterable, Equatable {
    case squashMerge = "squash"
    case mergeCommit = "merge"
    case cherryPick = "cherry-pick"

    var displayName: String {
        switch self {
        case .squashMerge: return L10n.DelegatedReview.strategySquash
        case .mergeCommit: return L10n.DelegatedReview.strategyMerge
        case .cherryPick: return L10n.DelegatedReview.strategyCherryPick
        }
    }

    var explanation: String {
        switch self {
        case .squashMerge: return L10n.DelegatedReview.strategySquashHint
        case .mergeCommit: return L10n.DelegatedReview.strategyMergeHint
        case .cherryPick: return L10n.DelegatedReview.strategyCherryPickHint
        }
    }
}

extension GitService {

    // MARK: - Listing review state

    /// Standard output of a review read. A failed read throws git's message, so
    /// it can never pass for a branch with no changes.
    private func reviewOutput(_ arguments: [String], at path: String) async throws -> String {
        let result = await runGitWithStatus(arguments, at: path)
        guard result.exitCode == 0 else {
            let detail = result.stderr.trimmedNonEmpty ?? "exit code \(result.exitCode)"
            throw GitError.commandFailed("git \(arguments[0]) failed: \(detail)")
        }
        return result.stdout
    }

    /// List commits reachable from `headRef` but not from `baseRef`, newest first.
    func reviewCommits(at path: String, baseRef: String, headRef: String) async throws -> [ReviewCommit] {
        let format = "%H%x1f%h%x1f%s%x1f%an%x1f%ad"
        let output = try await reviewOutput(
            ["log", "--no-merges", "--date=short", "--pretty=format:\(format)", "\(baseRef)..\(headRef)"],
            at: path
        )

        return output
            .components(separatedBy: "\n")
            .compactMap { line -> ReviewCommit? in
                guard !line.isEmpty else { return nil }
                let parts = line.components(separatedBy: "\u{1f}")
                guard parts.count == 5 else { return nil }
                return ReviewCommit(
                    sha: parts[0],
                    shortSha: parts[1],
                    subject: parts[2],
                    author: parts[3],
                    date: parts[4]
                )
            }
    }

    /// File-level changes between `baseRef` and `headRef` (treats every file as
    /// "unstaged" for display alongside uncommitted changes).
    func reviewChangedFiles(at path: String, baseRef: String, headRef: String) async throws -> [GitFileChange] {
        let output = try await reviewOutput(
            ["diff", "--name-status", "\(baseRef)...\(headRef)"],
            at: path
        )

        var changes: [GitFileChange] = []
        for line in output.components(separatedBy: "\n") where !line.isEmpty {
            let columns = line.components(separatedBy: "\t")
            guard let statusToken = columns.first, let firstStatusChar = statusToken.first else { continue }

            let path: String
            if firstStatusChar == "R" || firstStatusChar == "C" {
                guard columns.count >= 3 else { continue }
                path = columns[2]
            } else {
                guard columns.count >= 2 else { continue }
                path = columns[1]
            }

            let status = changeStatus(from: firstStatusChar)
            changes.append(GitFileChange(path: path, status: status, isStaged: false))
        }
        return changes
    }

    /// Hunks for a single file between `baseRef` and `headRef`.
    func reviewDiff(at path: String, baseRef: String, headRef: String, file: String) async throws -> [DiffHunk] {
        let output = try await reviewOutput(
            ["diff", "\(baseRef)...\(headRef)", "--", file],
            at: path
        )
        return output.isEmpty ? [] : parseDiffOutput(output)
    }

    /// Raw textual diff between `baseRef` and `headRef`. Used by the
    /// review-bot preflight, which feeds the entire diff to Harn's
    /// `secret_scan` and `self_review` builtins.
    func diffText(at path: String, baseRef: String, headRef: String) async throws -> String {
        try await reviewOutput(["diff", "\(baseRef)...\(headRef)"], at: path)
    }

    /// Numeric `--shortstat` summary for the review range.
    func reviewSummary(at path: String, baseRef: String, headRef: String) async throws -> ReviewSummary {
        let output = try await reviewOutput(
            ["diff", "--shortstat", "\(baseRef)...\(headRef)"],
            at: path
        )
        return ReviewSummary(parsing: output)
    }

    // MARK: - Apply / merge actions

    /// Apply the worker branch onto the current branch of the target repo.
    /// Caller must ensure the target working tree is clean — this method will
    /// throw if it is not, so the user can decide whether to stash or discard.
    func applyDelegatedWork(
        targetRepoPath: String,
        sourceBranch: String,
        baseRef: String,
        strategy: ApplyStrategy,
        message: String?
    ) async throws {
        // Asked once: a merge without its commit would leave the tree half changed.
        guard await Self.mayChange(targetRepoPath, openedFolder: projectRoot) else {
            throw GitError.commandFailed(Self.needsTrustMessage)
        }
        func git(_ arguments: [String]) async -> GitProcessResult {
            await Self.runGit(arguments, at: targetRepoPath, trusted: true)
        }
        try await ensureCleanWorkingTree(at: targetRepoPath)

        switch strategy {
        case .squashMerge:
            let mergeResult = await git(["merge", "--squash", sourceBranch])
            if mergeResult.exitCode != 0 {
                throw GitError.commandFailed("git merge --squash failed: \(mergeResult.stderr)")
            }
            let commitMessage = message?.trimmedNonEmpty ?? "Apply delegated work from \(sourceBranch)"
            let commitResult = await git(["commit", "-m", commitMessage])
            if commitResult.exitCode != 0 {
                throw GitError.commandFailed("git commit failed: \(commitResult.stderr)")
            }

        case .mergeCommit:
            var args = ["merge", "--no-ff", sourceBranch]
            if let commitMessage = message?.trimmedNonEmpty {
                args += ["-m", commitMessage]
            }
            let result = await git(args)
            if result.exitCode != 0 {
                throw GitError.commandFailed("git merge --no-ff failed: \(result.stderr)")
            }

        case .cherryPick:
            let result = await git(["cherry-pick", "\(baseRef)..\(sourceBranch)"])
            if result.exitCode != 0 {
                throw GitError.commandFailed("git cherry-pick failed: \(result.stderr)")
            }
        }
    }

    /// Export the commits between `baseRef` and `headRef` as `.patch` files
    /// using `git format-patch`. Returns the absolute paths of the new files.
    @discardableResult
    func exportPatch(
        sourceRepoPath: String,
        baseRef: String,
        headRef: String,
        outputDirectory: String
    ) async throws -> [String] {
        try FileManager.default.createDirectory(
            atPath: outputDirectory,
            withIntermediateDirectories: true
        )

        let result = await runGitWithStatus(
            ["format-patch", "-o", outputDirectory, "\(baseRef)..\(headRef)"],
            at: sourceRepoPath
        )
        if result.exitCode != 0 {
            throw GitError.commandFailed("git format-patch failed: \(result.stderr)")
        }

        return result.stdout
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { line -> String in
                if (line as NSString).isAbsolutePath {
                    return (line as NSString).standardizingPath
                }
                return ((sourceRepoPath as NSString).appendingPathComponent(line) as NSString).standardizingPath
            }
    }

    /// Push the source branch and open a pull request via the `gh` CLI.
    /// Returns the URL printed by `gh pr create` plus the review-bot
    /// outcome (when one ran). When the bot reports a blocking finding
    /// and policy gates on blocking, this throws before pushing — the
    /// branch stays local until the user remediates. A self-review that
    /// throws because it could not read the changes also stops the push.
    @discardableResult
    func openPullRequest(
        request: PullRequestRequest,
        ghExecutablePath: String? = nil,
        selfReview: ((PullRequestRequest) async throws -> ReviewBotPreflightOutcome?)? = nil
    ) async throws -> OpenPullRequestResult {
        let reviewOutcome = try await selfReview?(request)
        if case .blocked = reviewOutcome?.decision {
            throw GitError.commandFailed(reviewBotBlockedMessage(reviewOutcome))
        }

        let effectiveBody = ReviewBotPreflight.mergeIntoBody(
            request.body,
            addendum: reviewOutcome?.bodyAddendum ?? ""
        )

        let pushResult = await runGitWithStatus(
            ["push", "--set-upstream", "origin", request.sourceBranch],
            at: request.sourceRepoPath
        )
        if pushResult.exitCode != 0 {
            throw GitError.commandFailed("git push failed: \(pushResult.stderr)")
        }

        var args = [
            "pr", "create",
            "--head", request.sourceBranch,
            "--base", request.baseBranch,
            "--title", request.title
        ]
        args += ["--body", effectiveBody.trimmedNonEmpty ?? ""]
        if request.draft {
            args.append("--draft")
        }

        let resolvedGh = ghExecutablePath ?? Self.locateGhExecutable()
        guard let ghPath = resolvedGh else {
            throw GitError.commandFailed("gh CLI not found. Install it from https://cli.github.com to open pull requests.")
        }

        let result = await Self.runProcess(executable: ghPath, arguments: args, workingDirectory: request.sourceRepoPath)
        if result.exitCode != 0 {
            throw GitError.commandFailed("gh pr create failed: \(result.stderr)")
        }
        let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = trimmed.components(separatedBy: "\n").last ?? trimmed
        return OpenPullRequestResult(url: url, reviewOutcome: reviewOutcome)
    }

    private func reviewBotBlockedMessage(_ outcome: ReviewBotPreflightOutcome?) -> String {
        let summary = outcome?.summary ?? "review_captain blocked the pull request."
        guard let receipt = outcome?.receipt, !receipt.findings.isEmpty else {
            return summary
        }
        let highlights = receipt.findings
            .prefix(3)
            .map { "• [\($0.severity)] \($0.title)" }
            .joined(separator: "\n")
        return "\(summary)\n\n\(highlights)"
    }

    // MARK: - Helpers

    /// Throws if the working tree at `path` has uncommitted changes.
    func ensureCleanWorkingTree(at path: String) async throws {
        let result = await runGitWithStatus(["status", "--porcelain"], at: path)
        if result.exitCode != 0 {
            throw GitError.commandFailed("git status failed: \(result.stderr)")
        }
        let dirty = !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if dirty {
            throw GitError.commandFailed(L10n.DelegatedReview.errorDirtyWorkingTree)
        }
    }

    /// Default suggestion for the squash commit message, derived from worker
    /// metadata if available and the latest commit subject otherwise.
    func suggestedCommitMessage(
        at path: String,
        baseRef: String,
        headRef: String,
        taskDescription: String?
    ) async -> String {
        if let taskDescription = taskDescription?.trimmedNonEmpty {
            return taskDescription
        }
        let result = await runGitWithStatus(
            ["log", "-1", "--pretty=format:%s", headRef],
            at: path
        )
        let subject = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !subject.isEmpty { return subject }
        let normalised = headRef.replacingOccurrences(of: "/", with: " ")
        return "Apply work from \(normalised)"
    }

    /// Resolve the absolute commit SHA for a ref, or return the ref unchanged
    /// if rev-parse fails. Makes review actions tolerant of detached worktrees.
    func resolveSha(at path: String, ref: String) async -> String {
        let result = await runGitWithStatus(["rev-parse", ref], at: path)
        guard result.exitCode == 0 else { return ref }
        let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? ref : trimmed
    }

    // MARK: - Process plumbing

    static func locateGhExecutable() -> String? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/gh")
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    /// Git in a project folder. Until the folder is trusted this only reads.
    private nonisolated static func mayChange(_ directory: String, openedFolder: String?) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            [directory, openedFolder].compactMap { $0 }.contains(where: WorkspaceTrustStore.shared.allowsProjectPrograms(in:))
        }.value
    }

    nonisolated static func runGit(
        _ arguments: [String], at directory: String, openedFolder: String? = nil, trusted: Bool? = nil
    ) async -> GitProcessResult {
        let trusted = if let trusted { trusted } else { await mayChange(directory, openedFolder: openedFolder) }
        let launch = await Task.detached(priority: .userInitiated) {
            ProjectGit.launch(arguments, at: directory, trusted: trusted)
        }.value
        guard let launch else {
            return GitProcessResult(stdout: "", stderr: needsTrustMessage, exitCode: -1)
        }
        return await runProcess(
            executable: launch.executable, arguments: launch.arguments,
            workingDirectory: directory, environment: launch.environment
        )
    }

    nonisolated static func runProcess(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> GitProcessResult {
        await Task.detached(priority: .userInitiated) {
            switch SubprocessDrain.capture(
                executable: executable, arguments: arguments,
                currentDirectory: workingDirectory,
                environment: environment, timeout: nil
            ) {
            case .success(let output):
                return GitProcessResult(stdout: output.stdout, stderr: output.stderr, exitCode: Int(output.exitCode))
            case .failure(let failure):
                let message: String
                if case .launchFailed(let detail) = failure.error {
                    message = detail
                } else {
                    message = failure.error.localizedDescription
                }
                return GitProcessResult(stdout: failure.output.stdout, stderr: message, exitCode: -1)
            }
        }.value
    }
}

// MARK: - Review summary

struct ReviewSummary: Equatable {
    let filesChanged: Int
    let insertions: Int
    let deletions: Int

    static let empty = ReviewSummary(filesChanged: 0, insertions: 0, deletions: 0)

    init(filesChanged: Int, insertions: Int, deletions: Int) {
        self.filesChanged = filesChanged
        self.insertions = insertions
        self.deletions = deletions
    }

    /// Parse `git diff --shortstat` output, e.g. `" 3 files changed, 11 insertions(+), 2 deletions(-)"`.
    init(parsing shortstat: String) {
        let line = shortstat.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty {
            self = .empty
            return
        }
        var files = 0, ins = 0, dels = 0
        for segment in line.components(separatedBy: ",") {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            let firstNumber = trimmed.split(whereSeparator: { !$0.isNumber }).first.map(String.init) ?? ""
            let value = Int(firstNumber) ?? 0
            if trimmed.contains("file") {
                files = value
            } else if trimmed.contains("insertion") {
                ins = value
            } else if trimmed.contains("deletion") {
                dels = value
            }
        }
        self.init(filesChanged: files, insertions: ins, deletions: dels)
    }
}

// MARK: - Internal helpers
