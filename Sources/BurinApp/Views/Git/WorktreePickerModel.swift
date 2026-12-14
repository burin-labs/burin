//
//  WorktreePickerModel.swift
//  burin
//
//  Presentation helpers for the git worktree picker.
//

import Foundation

struct WorktreePickerOption: Identifiable, Equatable {
    var id: String { path }

    let path: String
    let title: String
    let subtitle: String
    let isCurrent: Bool
}

enum WorktreePickerModel {
    static func options(from worktrees: [WorktreeInfo]) -> [WorktreePickerOption] {
        worktrees.map { info in
            WorktreePickerOption(
                path: info.path,
                title: title(for: info),
                subtitle: subtitle(for: info),
                isCurrent: info.isCurrent
            )
        }
    }

    static func shouldShowPicker(for worktrees: [WorktreeInfo]) -> Bool {
        options(from: worktrees).count > 1
    }

    static func currentOption(from worktrees: [WorktreeInfo]) -> WorktreePickerOption? {
        options(from: worktrees).first(where: \.isCurrent)
    }

    private static func title(for info: WorktreeInfo) -> String {
        if let branch = info.branch, !branch.isEmpty {
            return branch
        }
        let shortHead = String(info.head.prefix(7))
        return shortHead.isEmpty ? String(localized: "Detached HEAD") : String(localized: "Detached \(shortHead)")
    }

    private static func subtitle(for info: WorktreeInfo) -> String {
        var details: [String] = [URL(fileURLWithPath: info.path, isDirectory: true).lastPathComponent]
        if info.isMain {
            details.append(L10n.Worktrees.mainWorktree)
        }
        if info.isCurrent {
            details.append(L10n.Worktrees.current)
        }
        return details.joined(separator: " - ")
    }
}
