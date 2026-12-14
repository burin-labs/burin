//
//  WorkspaceSearchIgnorePolicy.swift
//  BurinCore
//

import Foundation

/// The ignore rules a workspace search obeys, stated once so every backend
/// obeys the same ones.
///
/// The policy is deliberately narrow: **the repository's own ignore set, and
/// nothing else.** A workspace outside a repository is not filtered at all.
/// Anything wider makes results depend on the machine — a developer's personal
/// global gitignore would silently shape what an agent can find, and two
/// people running the identical search would get different answers with no
/// signal that they had.
///
/// This matters for parity, not just tidiness: the deterministic search tool
/// this capability mirrors scopes its walk the same way, and two surfaces that
/// agree on globs but disagree on the candidate set still disagree on results.
enum WorkspaceSearchIgnorePolicy {

    /// Flags that make ripgrep implement exactly this policy rather than its
    /// own (wider) default stack.
    ///
    /// Verified against ripgrep 15.2.0's own `--help` text rather than
    /// recalled:
    /// - `--no-ignore-dot` drops `.ignore` *and* `.rgignore` — both in one
    ///   flag. Dropping both is what this policy wants: ripgrep cannot be told
    ///   to honor one and not the other, and `git check-ignore` cannot
    ///   evaluate either. The deterministic search tool stopped honoring
    ///   `.ignore` in harn#7062, so the two surfaces now agree. See the
    ///   `.ignore` section of `workspace-search-contract.harn`.
    /// - `--no-ignore-global` drops `core.excludesFile`, i.e. the user's
    ///   personal global gitignore. This is the one that makes results depend
    ///   on whose machine ran the search.
    /// - `--no-ignore-exclude` drops `.git/info/exclude`, which is local
    ///   repository configuration rather than the shared, committed ignore set.
    ///
    /// Two flags are deliberately **not** set:
    /// - `--no-ignore-vcs` would drop `.gitignore` itself, which is the one
    ///   source the policy keeps.
    /// - `--no-ignore-parent` looks like it belongs here and does not. When the
    ///   search path is a subdirectory, the repository's own root `.gitignore`
    ///   *is* a parent ignore file; disabling parent traversal would therefore
    ///   silently stop honoring the repository ignore set for every
    ///   subdirectory search — the exact opposite of the policy. The
    ///   conformance fixtures pin this rather than leaving it to the reading.
    static let ripgrepFlags = [
        "--no-ignore-dot",
        "--no-ignore-global",
        "--no-ignore-exclude"
    ]

    /// Directories the walk never descends into, independent of any ignore
    /// file. These are build and dependency output that no content search
    /// wants, and they are skipped even outside a repository so an unmanaged
    /// directory does not drag `node_modules` into every result.
    static let alwaysSkippedDirectories: Set<String> = [
        "node_modules",
        ".build",
        ".git"
    ]

    /// Whether a directory entry is skipped before any ignore file is
    /// consulted. Hidden entries are skipped to match the deterministic tool's
    /// default of not walking dotfiles unless asked.
    static func skipsWithoutConsultingIgnoreFiles(entryName: String) -> Bool {
        entryName.hasPrefix(".") || alwaysSkippedDirectories.contains(entryName)
    }
}
