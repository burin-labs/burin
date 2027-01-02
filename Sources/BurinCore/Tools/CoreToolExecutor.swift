//
//  CoreToolExecutor.swift
//  BurinCore
//
//  Changes files for the assistant, inside the open folders, and keeps the list
//  of what it changed. ToolExecutor in BurinApp sets the folders from a workspace.
//

import Foundation

open class CoreToolExecutor {
    public private(set) var projectRoot: String
    public let fm = FileManager.default

    /// Tracks files changed during this executor's lifetime
    public var changedFiles: [ChangedFile] = []
    /// How many of them an earlier answer already handed to the review.
    var reviewedChanges = 0
    /// What a file held right before a change that Harn announced.
    var announcedFiles: [String: Data?] = [:]
    /// Files Harn wrote without the app. Their old text is not known here.
    var otherChangedPaths: [String] = []

    /// Serializes every in-process executor and approval mutation boundary.
    static let fileMutationLock = MutexBox<Void>(initialState: ())

    /// Additional project roots that allow both read and write host operations.
    public var additionalRoots: [String] = []
    /// Additional project roots that allow read/search host operations only.
    public var readOnlyAdditionalRoots: [String] = []

    /// Optional per-run root for repo-scoped agents. When set, file tools
    /// resolve relative paths inside this root and reject paths outside it.
    public var pathRestrictionRoot: String?

    /// Roots a deferred approval may still write when it eventually resolves.
    public var writableRoots: [String] {
        pathRestrictionRoot.map { [$0] } ?? ([projectRoot] + additionalRoots)
    }

    #if canImport(AppKit)
    /// Strategy used by `delete_file` to move a file to the system Trash on
    /// macOS. Overridable so tests don't leave artifacts in the developer's
    /// real `~/.Trash`. Default delegates to `FileManager.trashItem`.
    /// Apple-platform only — Linux/Windows route deletes through the
    /// project-local `.burin/trash/` fallback in `CoreToolExecutor+FileOps`
    /// and never invoke this handler.
    /// Returns where the item is now, so that it can be put back.
    public var trashHandler: (URL) throws -> URL? = { url in
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        return trashed as URL?
    }
    #endif

    public required init(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    public func applyWorkspace(
        projectRoot: String,
        additionalRoots: [String],
        readOnlyAdditionalRoots: [String] = []
    ) {
        let newRoot = Self.normalizedWorkspacePath(projectRoot)
        let newAdditionalRoots = Self.uniqueWorkspacePaths(additionalRoots)
            .filter { !$0.isEmpty && $0 != newRoot }
        let newReadOnlyAdditionalRoots = Self.uniqueWorkspacePaths(readOnlyAdditionalRoots)
            .filter { !$0.isEmpty && $0 != newRoot && !newAdditionalRoots.contains($0) }
        if self.projectRoot != newRoot {
            changedFiles.removeAll()
            reviewedChanges = 0
            announcedFiles.removeAll()
            otherChangedPaths.removeAll()
        }
        self.projectRoot = newRoot
        self.additionalRoots = newAdditionalRoots
        self.readOnlyAdditionalRoots = newReadOnlyAdditionalRoots
        if let restriction = pathRestrictionRoot {
            let normalizedRestriction = Self.normalizedWorkspacePath(restriction)
            if Self.validateResolvedPath(normalizedRestriction, roots: [newRoot] + newAdditionalRoots) == nil {
                pathRestrictionRoot = normalizedRestriction
            } else {
                pathRestrictionRoot = nil
            }
        }
    }

    private static func normalizedWorkspacePath(_ path: String) -> String {
        path.isEmpty ? "" : (path as NSString).standardizingPath
    }

    private static func uniqueWorkspacePaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths
            .map(normalizedWorkspacePath)
            .filter { seen.insert($0).inserted }
    }

    // MARK: - Helpers

    public func resolvePath(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        return ((pathRestrictionRoot ?? projectRoot) as NSString).appendingPathComponent(path)
    }

    /// Check if a resolved path is within any of the project roots.
    /// Returns nil if safe, or an error message if the path escapes all roots.
    public func validatePathInProject(_ resolved: String) -> String? {
        let allRoots = pathRestrictionRoot.map { [$0] } ?? ([projectRoot] + additionalRoots)
        return Self.validateResolvedPath(resolved, roots: allRoots)
    }

    /// Check if a resolved path can be read from the workspace. Read-only
    /// additional roots are accepted here but deliberately excluded from
    /// `validatePathInProject`, which gates writes and mutations.
    public func validatePathForRead(_ resolved: String) -> String? {
        let allRoots = pathRestrictionRoot.map { [$0] }
            ?? ([projectRoot] + additionalRoots + readOnlyAdditionalRoots)
        return Self.validateResolvedPath(resolved, roots: allRoots)
    }

    static func validateResolvedPath(
        _ resolved: String, roots: [String], ownFolders: [String] = CoreToolExecutor.ownFolders
    ) -> String? {
        if let refusal = ownFolderRefusal(resolved, roots: roots, ownFolders: ownFolders) { return refusal }
        return roots.contains { pathIsContained(resolved, inRoot: $0) } ? nil : outsideMessage(resolved, roots: roots)
    }

    static func outsideMessage(_ path: String, roots: [String]) -> String {
        guard let root = roots.first else {
            return "Path '\(path)' cannot be validated because no project root is configured."
        }
        guard roots.count == 1 else {
            return "Path '\(path)' is outside all project directories. File operations are restricted to: \(roots.joined(separator: ", "))."
        }
        return "Path '\(path)' is outside the project directory. File operations are restricted to the project root (\(root))."
    }

    static var ownFolders: [String] { [BurinPlatformPaths.burinDirectory, BurinPlatformPaths.userConfigDirectory] }

    /// Takes the path as the call wrote it: once links are followed, its name is gone.
    static func ownFolderRefusal(
        _ path: String, roots: [String], ownFolders: [String] = CoreToolExecutor.ownFolders
    ) -> String? {
        guard ownFolders.contains(where: { linksInto($0, path: path, project: roots.first ?? "") }) else { return nil }
        return "Path '\(path)' leads into Burin's own folder, which is closed to the assistant."
    }

    /// Whether `path` lies in one of Burin's folders under a name that doesn't say so,
    /// or that names another entry of that folder.
    ///
    /// What may be read under its own name is decided in `lib/host/file-access.harn`,
    /// which can't follow every link this process can.
    private static func linksInto(_ folder: String, path: String, project: String) -> Bool {
        func entry(_ path: String, in folder: String) -> String? {
            let path = path.lowercased() + "/", folder = folder.lowercased() + "/"
            return path.hasPrefix(folder) ? String(path.dropFirst(folder.count).prefix { $0 != "/" }) : nil
        }
        let place = canonicalPathForContainment(folder)
        // Only the text: `standardizingPath` follows links when there is a `..`.
        let asWritten = { URL(fileURLWithPath: $0).standardized.path }
        let written = asWritten(path)
        guard let found = entry(canonicalPathForContainment(path), in: place) else { return false }
        let named = entry(written, in: asWritten(folder)) ?? entry(written, in: place)
        // An opened project that Burin keeps in its folder stays open under any name.
        let isInProject = entry(canonicalPathForContainment(project), in: place) != nil
            && pathIsContained(path, inRoot: project)
        return named != found && !isInProject
    }

    public static func pathIsContained(_ path: String, inRoot root: String) -> Bool {
        let canonicalPath = canonicalPathForContainment(path)
        let canonicalRoot = canonicalPathForContainment(root)
        if canonicalPath == canonicalRoot {
            return true
        }
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        return canonicalPath.hasPrefix(rootPrefix)
    }

    private static func canonicalPathForContainment(_ path: String) -> String {
        guard let real = ProjectFile.realPath(path) else { return "/.burin-invalid-symlink-loop" }
        // As the disk spells it: a Mac volume usually takes any case.
        var there = real, missing: [String] = []
        while there != "/", !FileManager.default.fileExists(atPath: there) {
            missing.append((there as NSString).lastPathComponent)
            there = (there as NSString).deletingLastPathComponent
        }
        there = (try? URL(fileURLWithPath: there).resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? there
        return missing.reversed().reduce(there) { ($0 as NSString).appendingPathComponent($1) }
    }
}
