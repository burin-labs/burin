//
//  MutationDirectories.swift
//  BurinCore
//
//  The one place an agent-driven file mutation (write, edit, move, create
//  directory) creates missing directories. When something that is not a
//  directory already occupies a path component, the mutation is refused and
//  nothing on disk changes. The blocking item is never removed: it may be
//  user content (`write README.md/x` must not destroy README.md), and a
//  removal here would bypass Trash, undo, and the approval prompt.
//

import Foundation

/// A mutation was refused because an existing non-directory sits where a
/// directory is needed. Nothing was changed on disk.
public struct BlockingPathComponentError: LocalizedError, Equatable, Sendable {
    /// What was attempted, phrased for the model: "write", "move to", ...
    public let action: String
    /// The path as the caller supplied it.
    public let displayPath: String
    /// The blocking component, relative to the project root when inside it.
    public let component: String

    public var errorDescription: String? {
        "Cannot \(action) \(displayPath): \(component) is a file, not a directory. Nothing was changed."
    }
}

enum MutationDirectories {
    /// Create `directory` and any missing ancestors.
    ///
    /// Throws `BlockingPathComponentError` before touching disk when the
    /// directory itself or any existing ancestor is not a directory (a regular
    /// file, a symlink to one, or a dangling symlink), and `ProjectFile.Failure`
    /// when the way there goes through a link.
    static func ensure(
        directory: String,
        action: String,
        displayPath: String,
        roots: [String]
    ) throws {
        try refuseBlocked(directory, action: action, displayPath: displayPath, projectRoot: roots.first)
        try ProjectFile.createFolder(directory, roots: roots)
    }

    /// Checks without creating anything.
    static func refuseBlocked(
        _ directory: String,
        action: String,
        displayPath: String,
        projectRoot: String?
    ) throws {
        if let blocking = firstBlockingComponent(of: directory) {
            throw BlockingPathComponentError(
                action: action,
                displayPath: displayPath,
                component: relativeDisplay(blocking, projectRoot: projectRoot)
            )
        }
    }

    /// Create the parent directory of `file`. See `ensure(directory:...)`.
    static func ensureParent(
        ofFile file: String,
        action: String,
        displayPath: String,
        roots: [String]
    ) throws {
        try ensure(
            directory: (file as NSString).deletingLastPathComponent,
            action: action,
            displayPath: displayPath,
            roots: roots
        )
    }

    /// The model-facing failure text: a refusal reads as-is, any other error
    /// is prefixed with `context` ("failed to write foo").
    static func failureMessage(_ error: Error, context: String) -> String {
        if let blocked = error as? BlockingPathComponentError {
            return blocked.localizedDescription
        }
        return "\(context): \(error.localizedDescription)"
    }

    /// The nearest existing item on the path from `directory` upward, when
    /// that item is not a directory. `nil` when the nearest existing item is a
    /// directory, so `createDirectory` can fill in the rest.
    static func firstBlockingComponent(of directory: String) -> String? {
        let fm = FileManager.default
        // Walk the path lexically. `standardizingPath` resolves symlinks on
        // Linux, which would name a link's target instead of the link.
        var current = directory
        while !current.isEmpty {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: current, isDirectory: &isDirectory) {
                return isDirectory.boolValue ? nil : current
            }
            // `fileExists` follows symlinks; a dangling link still occupies
            // the name and `createDirectory` cannot replace it.
            if (try? fm.attributesOfItem(atPath: current)) != nil {
                return current
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { return nil }
            current = parent
        }
        return nil
    }

    private static func relativeDisplay(_ path: String, projectRoot: String?) -> String {
        guard let projectRoot else { return path }
        let prefix = projectRoot.hasSuffix("/") ? projectRoot : projectRoot + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }
}
