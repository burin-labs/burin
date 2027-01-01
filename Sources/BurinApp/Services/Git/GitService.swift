//
//  GitService.swift
//  burin
//
//  Git integration service using Process to run git commands
//

import BurinCore
import Foundation
import Combine
import os

// MARK: - Git File Status

enum FileStatus: String, CaseIterable {
    case modified = "M"
    case added = "A"
    case deleted = "D"
    case untracked = "?"
    case renamed = "R"
}

struct GitFileStatus: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let status: FileStatus

    static func == (lhs: GitFileStatus, rhs: GitFileStatus) -> Bool {
        lhs.path == rhs.path && lhs.status == rhs.status
    }
}

// MARK: - Git File Change (for commit view)

struct GitFileChange: Identifiable, Equatable {
    let id = UUID()
    let path: String
    let status: ChangeStatus
    let isStaged: Bool

    enum ChangeStatus: String {
        case modified = "M"
        case added = "A"
        case deleted = "D"
        case untracked = "??"
        case renamed = "R"

        var label: String {
            switch self {
            case .modified: return String(localized: "Modified")
            case .added: return String(localized: "Added")
            case .deleted: return String(localized: "Deleted")
            case .untracked: return String(localized: "New")
            case .renamed: return String(localized: "Renamed")
            }
        }

        var shortBadge: String {
            switch self {
            case .modified: return "M"
            case .added: return "A"
            case .deleted: return "D"
            case .untracked: return "New"
            case .renamed: return "R"
            }
        }

        var iconColor: SwiftUI.Color {
            switch self {
            case .modified: return .orange
            case .added: return .green
            case .deleted: return .red
            case .untracked: return BurinColors.info
            case .renamed: return BurinColors.info
            }
        }
    }

    static func == (lhs: GitFileChange, rhs: GitFileChange) -> Bool {
        lhs.path == rhs.path && lhs.status == rhs.status && lhs.isStaged == rhs.isStaged
    }
}

import SwiftUI

let gitServiceLogger = Logger(subsystem: "com.burin.code", category: "GitService")

// MARK: - Git Service

@MainActor
class GitService: ObservableObject {
    @Published var currentBranch: String = ""
    @Published var changedFiles: [GitFileStatus] = []
    @Published var isGitRepo: Bool = false
    @Published var aheadBehind: (ahead: Int, behind: Int) = (0, 0)
    @Published var worktreeContext: WorktreeContext = .none
    @Published var worktrees: [WorktreeInfo] = []
    @Published var headCommitHash: String = ""

    // `nonisolated(unsafe)`: written only on the main actor; also read in
    // `deinit`, which has exclusive access to the dying instance.
    private nonisolated(unsafe) var refreshTimer: Timer?
    private(set) var projectRoot: String?
    nonisolated static let needsTrustMessage = String(localized: "Trust this folder to use Git here.")

    var hasUncommittedChanges: Bool {
        !changedFiles.isEmpty
    }

    func startMonitoring(projectRoot: String) {
        self.projectRoot = projectRoot
        refresh(projectRoot: projectRoot)
        stopMonitoring()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let root = self.projectRoot else { return }
                self.refresh(projectRoot: root)
            }
        }
    }

    func stopMonitoring() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    func refresh(projectRoot: String) {
        self.projectRoot = projectRoot
        Task {
            let branch = await getCurrentBranch(at: projectRoot)
            let status = await getStatus(at: projectRoot)
            let ab = await getAheadBehind(at: projectRoot)
            let wtContext = await detectWorktreeContext(at: projectRoot)
            let worktrees = await listWorktrees(at: projectRoot)

            guard self.projectRoot == projectRoot else { return }

            self.isGitRepo = !branch.isEmpty
            self.currentBranch = branch
            self.changedFiles = status
            self.aheadBehind = (ahead: ab.0, behind: ab.1)
            self.worktreeContext = wtContext
            self.worktrees = worktrees

            let newHead = await getHeadHash(at: projectRoot)
            if !newHead.isEmpty && newHead != self.headCommitHash {
                let oldHead = self.headCommitHash
                self.headCommitHash = newHead
                if !oldHead.isEmpty {
                    NotificationCenter.default.post(name: .commitDetected, object: nil)
                }
            }
        }
    }

    func getCurrentBranch(at path: String) async -> String {
        let output = await runGit(["rev-parse", "--abbrev-ref", "HEAD"], at: path)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func getStatus(at path: String) async -> [GitFileStatus] {
        let output = await runGit(["status", "--porcelain"], at: path)
        guard !output.isEmpty else { return [] }

        var results: [GitFileStatus] = []
        for line in output.components(separatedBy: "\n") where !line.isEmpty {
            guard line.count >= 3 else { continue }
            let statusIndex = line.index(line.startIndex, offsetBy: 0)
            let secondIndex = line.index(line.startIndex, offsetBy: 1)
            let pathStart = line.index(line.startIndex, offsetBy: 3)
            let filePath = String(line[pathStart...]).trimmingCharacters(in: .whitespaces)
            let indexStatus = line[statusIndex]
            let workTreeStatus = line[secondIndex]

            let fileStatus: FileStatus
            if indexStatus == "?" || workTreeStatus == "?" {
                fileStatus = .untracked
            } else if indexStatus == "R" || workTreeStatus == "R" {
                fileStatus = .renamed
            } else if indexStatus == "A" || workTreeStatus == "A" {
                fileStatus = .added
            } else if indexStatus == "D" || workTreeStatus == "D" {
                fileStatus = .deleted
            } else {
                fileStatus = .modified
            }

            results.append(GitFileStatus(path: filePath, status: fileStatus))
        }
        return results
    }

    private func getHeadHash(at path: String) async -> String {
        let output = await runGit(["rev-parse", "HEAD"], at: path)
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Branch review helpers

    /// Detect the default branch (main, master, or from remote HEAD)
    func detectDefaultBranch() async -> String {
        guard let root = projectRoot else { return "main" }
        // Try remote HEAD first (most reliable)
        let remoteHead = await runGit(["symbolic-ref", "refs/remotes/origin/HEAD"], at: root)
        let trimmed = remoteHead.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let last = trimmed.split(separator: "/").last {
            return String(last)
        }
        // Fall back to checking if main/master exist locally
        let mainCheck = await runGitWithStatus(["rev-parse", "--verify", "main"], at: root)
        if mainCheck.exitCode == 0 { return "main" }
        let legacyMainCheck = await runGitWithStatus(["rev-parse", "--verify", "master"], at: root)
        if legacyMainCheck.exitCode == 0 { return "master" }
        return "main"
    }

    /// Count commits on current branch ahead of the given base branch
    func commitsAheadOfBase(_ baseBranch: String) async -> Int {
        guard let root = projectRoot else { return 0 }
        let output = await runGit(["rev-list", "--count", "\(baseBranch)..HEAD"], at: root)
        return Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Get unified diff of current branch against a base branch (three-dot merge-base diff)
    func branchDiff(against baseBranch: String) async -> String {
        guard let root = projectRoot else { return "" }
        return await reviewDiff("\(baseBranch)...HEAD", at: root)
    }

    /// A diff for a review. Its format doesn't depend on the person's Git
    /// settings, and names stay as written: a path rule is matched against them.
    func reviewDiff(_ range: String, at root: String) async -> String {
        await runGit(
            [
                "-c", "core.quotePath=false", "diff", "--no-ext-diff", "--no-color",
                "--src-prefix=a/", "--dst-prefix=b/", range
            ],
            at: root
        )
    }

    func getAheadBehind(at path: String) async -> (Int, Int) {
        let output = await runGit(["rev-list", "--count", "--left-right", "HEAD...@{upstream}"], at: path)
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.components(separatedBy: "\t")
        guard parts.count == 2,
              let ahead = Int(parts[0]),
              let behind = Int(parts[1]) else {
            return (0, 0)
        }
        return (ahead, behind)
    }

    // MARK: - Private

    func changeStatus(from char: Character) -> GitFileChange.ChangeStatus {
        switch char {
        case "M": return .modified
        case "A": return .added
        case "D": return .deleted
        case "R": return .renamed
        case "?": return .untracked
        default: return .modified
        }
    }

    func runGit(_ arguments: [String], at workingDirectory: String) async -> String {
        let result = await runGitWithStatus(arguments, at: workingDirectory)
        return result.stdout
    }

    func runGitWithStatus(_ arguments: [String], at workingDirectory: String) async -> GitProcessResult {
        guard await Task.detached(priority: .userInitiated, operation: { ProjectGit.isAvailable }).value else {
            return GitProcessResult(stdout: "", stderr: WorkspaceGit.unavailableMessage, exitCode: -1)
        }
        return await Self.runGit(arguments, at: workingDirectory, openedFolder: projectRoot)
    }

    // Plain (nonisolated) deinit on purpose: an `isolated`-annotated deinit routes the final
    // release through `swift_task_deinitOnExecutor`, which aborts the process
    // on pre-macOS-26 Swift runtimes when the last release happens in a
    // synchronous context (swiftlang/swift#85663). Cleanup here is thread-safe,
    // so no actor hop is needed.
    deinit {
        refreshTimer?.invalidate()
    }
}

// MARK: - Git Errors

enum GitError: LocalizedError {
    case noProjectRoot
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .noProjectRoot:
            return String(localized: "No project root set. Open a folder first.")
        case .commandFailed(let message):
            return message
        }
    }
}

// MARK: - Git Process Result

struct GitProcessResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int
}
