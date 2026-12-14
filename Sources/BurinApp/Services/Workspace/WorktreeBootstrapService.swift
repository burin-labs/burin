//
//  WorktreeBootstrapService.swift
//  burin
//
//  Mirrors durable project intelligence from the main project into linked
//  worktrees so they open with the same cached index and enrichment state.
//

import Foundation
import BurinCore
import os

private let worktreeBootstrapLogger = Logger(subsystem: "com.burin.code", category: "WorktreeBootstrap")

enum WorktreeBootstrapService {
    /// Seed or refresh a linked worktree from its main project if needed.
    static func syncFromMainProjectIfNeeded(projectRoot: String) {
        guard let mainProjectRoot = mainProjectRoot(forWorktreePath: projectRoot) else { return }
        bootstrap(worktreePath: projectRoot, from: mainProjectRoot)
    }

    /// Seed or refresh a linked worktree without blocking editor startup.
    static func dispatchFromMainProjectIfNeeded(projectRoot: String) {
        guard let mainProjectRoot = mainProjectRoot(forWorktreePath: projectRoot) else { return }
        Task.detached(priority: .utility) {
            bootstrap(worktreePath: projectRoot, from: mainProjectRoot)
        }
    }

    /// Mirror durable project state from a parent project into a linked worktree.
    /// Existing newer worktree files win; missing or stale worktree files are refreshed.
    static func bootstrap(worktreePath: String, from parentProjectRoot: String) {
        let fileManager = FileManager.default

        do {
            try ensureDirectoryExists(atPath: burinDir(worktreePath), fileManager: fileManager)
            try ensureDirectoryExists(atPath: harnStateRoot(projectRoot: worktreePath), fileManager: fileManager)
        } catch {
            worktreeBootstrapLogger.error("Failed to create worktree state directories for \(worktreePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            AppLogger.shared.warn("worktree_bootstrap_directory_create_failed", data: [
                "worktree": worktreePath,
                "error": error.localizedDescription
            ])
            return
        }

        let result = WorktreeDispatcher.dispatchSync(
            worktreePath: worktreePath,
            from: parentProjectRoot,
            fileManager: fileManager
        )

        if !result.synced.isEmpty {
            AppLogger.shared.info("worktree_bootstrap", data: [
                "worktree": worktreePath,
                "parent": parentProjectRoot,
                "synced": result.synced.joined(separator: ", ")
            ])
        }
    }

    private static func harnStateRoot(projectRoot: String) -> String {
        HarnVMBridge.runtimePaths(projectRoot: projectRoot)?.stateRoot
            ?? (projectRoot as NSString).appendingPathComponent(".harn")
    }

    private static func mainProjectRoot(forWorktreePath worktreePath: String) -> String? {
        let gitPath = (worktreePath as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDirectory) else {
            return nil
        }
        guard !isDirectory.boolValue else { return nil }

        let contents: String
        do {
            contents = try String(contentsOfFile: gitPath, encoding: .utf8)
        } catch {
            worktreeBootstrapLogger.error("Failed to read worktree git pointer at \(gitPath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }

        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("gitdir: ") else { return nil }

        let gitDir = String(trimmed.dropFirst("gitdir: ".count))
        let worktreesDir = (gitDir as NSString).deletingLastPathComponent
        let mainGitDir = (worktreesDir as NSString).deletingLastPathComponent
        let mainProjectRoot = (mainGitDir as NSString).deletingLastPathComponent
        let standardizedMainRoot = (mainProjectRoot as NSString).standardizingPath
        let standardizedWorktreeRoot = (worktreePath as NSString).standardizingPath

        return standardizedMainRoot == standardizedWorktreeRoot ? nil : standardizedMainRoot
    }

    private static func ensureDirectoryExists(atPath path: String, fileManager: FileManager) throws {
        guard !path.isEmpty else { return }
        if !fileManager.fileExists(atPath: path) {
            try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
    }
}
