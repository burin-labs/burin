//
//  WorkspaceSearchScope.swift
//  BurinCore
//

import Foundation

/// A workspace search as the caller asked for it, before any backend sees it.
///
/// Every term a backend could interpret differently lives here and is compiled
/// centrally, so which executable happens to be installed cannot change the
/// answer.
struct WorkspaceSearchRequest {
    let pattern: String
    let scope: WorkspaceSearchScope
    let caseInsensitive: Bool
    let maxMatches: Int

    init(pattern: String, scope: WorkspaceSearchScope, caseInsensitive: Bool = false, maxMatches: Int = 100) {
        self.pattern = pattern
        self.scope = scope
        self.caseInsensitive = caseInsensitive
        self.maxMatches = maxMatches
    }
}

/// The single owner of *which files a workspace search covers*.
///
/// Search runs on whichever backend is installed, and each of them used to
/// decide scope for itself: one honored the glob, one ignored it entirely, and
/// one reduced it to a file extension after the last dot. The same request
/// therefore returned different answers on different machines. Scope is
/// compiled here once, and a backend either implements this scope exactly or
/// does not qualify to run a search.
///
/// The semantics are the ones pinned in `workspace-search-contract.harn`:
/// `path` scopes the walk, and a glob selects against each candidate's path
/// *relative to that path*, while the `path`-prefixed spelling of the same
/// glob selects the same files.
///
/// Both backends walk for themselves — ripgrep because its walker is what
/// makes it worth shelling out to, the native fallback because it has nothing
/// else — but neither decides what the glob selects. Both ask
/// ``selects(absolutePath:)``. Handing ripgrep the glob as `-g` was tried and
/// is wrong: ripgrep treats `-g` as an override that outranks `.gitignore`, so
/// it would answer a scoped question with ignored files the other backend
/// excludes.
struct WorkspaceSearchScope {
    /// Absolute, resolved directory the walk is confined to.
    let root: String
    /// The glob exactly as the caller spelled it, kept for diagnostics.
    let glob: String?

    private let matchers: [GlobMatcher]

    init(root: String, glob: String?) {
        self.root = root
        let trimmed = glob?.trimmingCharacters(in: .whitespaces)
        self.glob = (trimmed?.isEmpty ?? true) ? nil : trimmed
        self.matchers = Self.compile(glob: self.glob, root: root)
    }

    /// Whether the glob selects this file. A scope with no glob selects every
    /// file under `root`.
    func selects(absolutePath: String) -> Bool {
        guard !matchers.isEmpty else { return true }
        let relative = Self.relativePath(of: absolutePath, under: root)
        return matchers.contains { $0.matches(relative) }
    }

    // MARK: - Compilation

    /// A glob the caller qualified with the same directory they passed as
    /// `path` (`path: "src"` with `"src/registry.ts"`) names a file that,
    /// relative to the search root, is just `registry.ts`. Both spellings must
    /// select it. The comparison runs on a *trailing run* of the root's
    /// components because hosts resolve the caller's path to an absolute one
    /// while the glob stays relative; the longest run wins, and at least one
    /// glob component always survives so a glob naming only the root directory
    /// stays a filename pattern rather than a prefix.
    static func rootRelativeGlob(_ glob: String, root: String) -> String? {
        let rootParts = root.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map(String.init)
            .filter { $0 != "." && !$0.isEmpty }
        let globParts = glob.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard globParts.count > 1, !rootParts.isEmpty else { return nil }

        let maxDepth = min(rootParts.count, globParts.count - 1)
        var depth = maxDepth
        while depth >= 1 {
            if Array(rootParts.suffix(depth)) == Array(globParts.prefix(depth)) {
                return globParts.dropFirst(depth).joined(separator: "/")
            }
            depth -= 1
        }
        return nil
    }

    /// Every pattern spelling that must select the same files: the caller's
    /// own, its root-relative rewrite when the glob is path-qualified, and an
    /// any-depth form of each. The any-depth form is what lets `*.ts` match
    /// nested files; the bare form is what keeps it matching files sitting
    /// directly in the root.
    private static func patterns(glob: String?, root: String) -> [String] {
        guard let glob else { return [] }
        let normalized = glob.replacingOccurrences(of: "\\", with: "/")
        let stripped = normalized.hasPrefix("./") ? String(normalized.dropFirst(2)) : normalized

        var spellings = [stripped]
        if let relative = rootRelativeGlob(stripped, root: root), !relative.isEmpty {
            spellings.append(relative)
        }

        var out: [String] = []
        for spelling in spellings {
            out.append(spelling)
            if spelling != "*" && !spelling.hasPrefix("**/") {
                out.append("**/" + spelling)
            }
        }
        return out
    }

    private static func compile(glob: String?, root: String) -> [GlobMatcher] {
        patterns(glob: glob, root: root).map { GlobMatcher(pattern: $0) }
    }

    /// Path of `absolutePath` relative to `root`, forward-slash normalized.
    /// Falls back to the input when it does not sit under the root, which the
    /// walk should already have prevented.
    static func relativePath(of absolutePath: String, under root: String) -> String {
        let normalizedRoot = (root as NSString).standardizingPath
        let normalizedPath = (absolutePath as NSString).standardizingPath
        let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
        guard normalizedPath.hasPrefix(prefix) else { return normalizedPath }
        return String(normalizedPath.dropFirst(prefix.count))
    }
}
