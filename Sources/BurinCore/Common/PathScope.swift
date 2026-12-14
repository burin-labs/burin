// PathScope.swift
//
// Shared path-containment check used to keep store reads/writes scoped to a
// trusted root (home, workspace, or project directory). Previously copy-pasted
// verbatim into every AgentContext / Dashboard / UserPrefs store; consolidated
// here so the scoping rule has a single source of truth.

import Foundation

public enum PathScope {
    /// Returns `true` when `path` is `root` itself or lives underneath it.
    /// Normalizes a trailing slash on `root` so that, e.g., `/a/bc` is not
    /// treated as contained within `/a/b`.
    public static func contains(path: String, in root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}
