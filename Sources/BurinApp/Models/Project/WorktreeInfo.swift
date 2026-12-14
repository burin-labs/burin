//
//  WorktreeInfo.swift
//  burin
//
//  Data models for git worktree support
//

import Foundation

// MARK: - Worktree info (from git worktree list)

struct WorktreeInfo: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let head: String
    let branch: String?
    let isMain: Bool
    let isCurrent: Bool

    var branchName: String {
        branch ?? "(detached)"
    }

    var displayPath: String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

// MARK: - Worktree context (for the current window)

struct WorktreeContext: Equatable {
    let isWorktree: Bool
    let mainRepoPath: String?
    let baseBranch: String?
    let worktreeBranch: String?

    static let none = WorktreeContext(
        isWorktree: false,
        mainRepoPath: nil,
        baseBranch: nil,
        worktreeBranch: nil
    )
}

// MARK: - Shared path helper

/// Returns the .burin/ directory path for a given project root
func burinDir(_ projectRoot: String) -> String {
    (projectRoot as NSString).appendingPathComponent(".burin")
}
