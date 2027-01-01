//
//  GitService+Worktree.swift
//  burin
//
//  Git worktree operations: list, create, remove, detect context.
//

import Foundation
import BurinCore

extension GitService {

    // MARK: - Worktree Operations

    /// List all worktrees for the repository
    func listWorktrees(at path: String) async -> [WorktreeInfo] {
        let output = await runGit(["worktree", "list", "--porcelain"], at: path)
        guard !output.isEmpty else { return [] }

        var worktrees: [WorktreeInfo] = []
        var currentPath: String?
        var currentHead: String?
        var currentBranch: String?
        var isBare = false

        for line in output.components(separatedBy: "\n") {
            if line.hasPrefix("worktree ") {
                if let wtPath = currentPath {
                    worktrees.append(buildWorktreeInfo(
                        path: wtPath, head: currentHead, branch: currentBranch,
                        isFirstEntry: worktrees.isEmpty && !isBare, currentPath: path
                    ))
                }
                currentPath = String(line.dropFirst("worktree ".count))
                currentHead = nil
                currentBranch = nil
                isBare = false
            } else if line.hasPrefix("HEAD ") {
                currentHead = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                currentBranch = ref.hasPrefix("refs/heads/")
                    ? String(ref.dropFirst("refs/heads/".count))
                    : ref
            } else if line == "bare" {
                isBare = true
            }
        }

        if let wtPath = currentPath {
            worktrees.append(buildWorktreeInfo(
                path: wtPath, head: currentHead, branch: currentBranch,
                isFirstEntry: worktrees.isEmpty && !isBare, currentPath: path
            ))
        }

        return worktrees
    }

    private func buildWorktreeInfo(
        path: String, head: String?, branch: String?,
        isFirstEntry: Bool, currentPath: String
    ) -> WorktreeInfo {
        let normalizedPath = (path as NSString).standardizingPath
        let normalizedCurrentPath = (currentPath as NSString).standardizingPath
        return WorktreeInfo(
            path: normalizedPath,
            head: head ?? "",
            branch: branch,
            isMain: isFirstEntry,
            isCurrent: normalizedPath == normalizedCurrentPath
        )
    }

    /// Create a new worktree
    func createWorktree(
        at projectRoot: String,
        branch: String,
        baseBranch: String?,
        targetPath: String,
        createNewBranch: Bool
    ) async throws {
        var args = ["worktree", "add"]
        if createNewBranch {
            args += ["-b", branch]
        }
        args.append(targetPath)
        if let base = baseBranch {
            args.append(base)
        } else if !createNewBranch {
            args.append(branch)
        }

        let result = await runGitWithStatus(args, at: projectRoot)
        if result.exitCode != 0 {
            throw GitError.commandFailed("git worktree add failed: \(result.stderr)")
        }
    }

    /// Remove a worktree
    func removeWorktree(at projectRoot: String, worktreePath: String, force: Bool = false) async throws {
        var args = ["worktree", "remove"]
        if force { args.append("--force") }
        args.append(worktreePath)

        let result = await runGitWithStatus(args, at: projectRoot)
        if result.exitCode == 0 {
            _ = await runGitWithStatus(["worktree", "prune"], at: projectRoot)
            return
        }

        let cleanupResult = WorktreeRemovalArtifactCleaner.cleanDisposableArtifacts(at: worktreePath)
        let retry = await runGitWithStatus(args, at: projectRoot)
        if retry.exitCode == 0 {
            _ = await runGitWithStatus(["worktree", "prune"], at: projectRoot)
            return
        }

        throw GitError.commandFailed(
            WorktreeRemovalArtifactCleaner.errorMessage(
                initialError: result.stderr,
                retryError: retry.stderr,
                cleanupFailures: cleanupResult.failures
            )
        )
    }

    /// Detect whether the given path is a worktree and resolve its context
    func detectWorktreeContext(at path: String) async -> WorktreeContext {
        let gitPath = (path as NSString).appendingPathComponent(".git")
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: gitPath, isDirectory: &isDir) else {
            return .none
        }

        if isDir.boolValue {
            return .none
        }

        let content: String
        do {
            content = try String(contentsOfFile: gitPath, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return .none
        } catch {
            gitServiceLogger.error("Failed to read .git worktree pointer at \(gitPath): \(error.localizedDescription)")
            return .none
        }

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("gitdir: ") else {
            return .none
        }

        let gitDir = String(trimmed.dropFirst("gitdir: ".count))
        let worktreesDir = (gitDir as NSString).deletingLastPathComponent
        // A submodule's `.git` is a file too, and points into `.git/modules`.
        guard (worktreesDir as NSString).lastPathComponent == "worktrees" else { return .none }
        let mainGitDir = (worktreesDir as NSString).deletingLastPathComponent
        let mainRepoPath = (mainGitDir as NSString).deletingLastPathComponent

        let currentBranch = await getCurrentBranch(at: path)

        var baseBranch: String?
        for candidate in ["main", "master", "develop"] {
            let branchCheck = await runGitWithStatus(["rev-parse", "--verify", candidate], at: path)
            guard branchCheck.exitCode == 0 else { continue }
            let mergeBase = await runGitWithStatus(["merge-base", "HEAD", candidate], at: path)
            if mergeBase.exitCode == 0 {
                baseBranch = candidate
                break
            }
        }

        return WorktreeContext(
            isWorktree: true,
            mainRepoPath: mainRepoPath,
            baseBranch: baseBranch,
            worktreeBranch: currentBranch.isEmpty ? nil : currentBranch
        )
    }

    /// Get available local branches (for worktree creation UI)
    func getLocalBranches(at path: String) async -> [String] {
        let output = await runGit(["branch", "--format=%(refname:short)"], at: path)
        return output
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

struct WorktreeRemovalCleanupResult: Equatable {
    var removedPaths: [String]
    var failures: [String: String]
}

enum WorktreeRemovalArtifactCleaner {
    private static let defaultDisposablePaths = [
        "target",
        ".target",
        ".build",
        ".harn",
        "node_modules",
        "Pods",
        ".venv",
        "venv",
        "__pycache__",
        ".codex",
        ".burin",
        ".DS_Store"
    ]

    private static let disposableStrategies: Set<RepoArtifactPolicy.Strategy> = [
        .exclude,
        .isolatePerWorktree,
        .linkOrInstallFromLockfile
    ]

    static func cleanDisposableArtifacts(
        at worktreePath: String,
        fileManager: FileManager = .default
    ) -> WorktreeRemovalCleanupResult {
        let root = (worktreePath as NSString).standardizingPath
        var removed: [String] = []
        var failures: [String: String] = [:]

        for relativePath in disposablePaths(for: root, fileManager: fileManager) {
            let target = (root as NSString).appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: target, isDirectory: &isDirectory) else {
                continue
            }
            do {
                try ProjectHousekeeping.removeTree(relativePath, in: root)
                removed.append(relativePath)
            } catch {
                failures[relativePath] = error.localizedDescription
            }
        }

        return WorktreeRemovalCleanupResult(removedPaths: removed, failures: failures)
    }

    static func disposablePaths(for worktreePath: String, fileManager: FileManager = .default) -> [String] {
        var paths = defaultDisposablePaths.compactMap(normalizeDisposablePath)
        if let profile = try? RepoEnvironmentProfile.load(projectRoot: worktreePath, fileManager: fileManager) {
            paths += profile.artifactPolicies.compactMap { policy in
                guard disposableStrategies.contains(policy.strategy) else { return nil }
                return normalizeDisposablePath(policy.path)
            }
        }
        return stableDisposablePaths(paths)
    }

    static func errorMessage(
        initialError: String,
        retryError: String,
        cleanupFailures: [String: String]
    ) -> String {
        let retry = retryError.trimmingCharacters(in: .whitespacesAndNewlines)
        let initial = initialError.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = "git worktree remove failed"
        if !retry.isEmpty {
            message += ": \(retry)"
        }
        if !cleanupFailures.isEmpty {
            message += "; cleanup failed for \(cleanupFailureSummary(cleanupFailures))"
        }
        if !initial.isEmpty && initial != retry {
            message += " (initial error: \(initial))"
        }
        return message
    }

    private static func stableDisposablePaths(_ paths: [String]) -> [String] {
        Array(Set(paths)).sorted {
            let lhsDepth = $0.filter { $0 == "/" }.count
            let rhsDepth = $1.filter { $0 == "/" }.count
            if lhsDepth == rhsDepth {
                return $0 < $1
            }
            return lhsDepth < rhsDepth
        }
    }

    private static func normalizeDisposablePath(_ raw: String) -> String? {
        var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        while normalized.hasPrefix("./") {
            normalized.removeFirst(2)
        }
        guard isSafeDisposablePath(normalized) else { return nil }
        return normalized
    }

    private static func isSafeDisposablePath(_ path: String) -> Bool {
        guard !path.isEmpty, path != ".git", !path.hasPrefix(".git/") else {
            return false
        }
        guard !path.hasPrefix("/") else {
            return false
        }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { component in
            !component.isEmpty && component != "." && component != ".."
        }
    }

    private static func cleanupFailureSummary(_ failures: [String: String]) -> String {
        let entries = failures
            .sorted { $0.key < $1.key }
            .prefix(3)
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "; ")
        let remaining = failures.count - min(failures.count, 3)
        if remaining > 0 {
            return "\(entries); +\(remaining) more"
        }
        return entries
    }
}
