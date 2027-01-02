//
//  CoreToolExecutor.swift
//  BurinCore
//
//  Base tool executor: handles all file ops, commands, and refactoring tools
//  that don't require @MainActor singletons. ToolExecutor in BurinApp subclasses
//  this to add LSP, MCP, and project context tools.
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

    /// In-session cache for file reads
    public var fileReadCache: [String: (content: String, timestamp: Date)] = [:]
    public var cacheHits: Int = 0
    public let cacheMaxAge: TimeInterval = 30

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

    /// Tracks raw file content for diff-based re-reads
    public var lastSeenContent: [String: String] = [:]

    /// Optional LSP manager for auto-injecting diagnostics after edits.
    public var lspManager: (any LSPRPCManaging)?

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
        let rootChanged = self.projectRoot != newRoot
        let rootsChanged = self.additionalRoots != newAdditionalRoots
            || self.readOnlyAdditionalRoots != newReadOnlyAdditionalRoots
        self.projectRoot = newRoot
        self.additionalRoots = newAdditionalRoots
        self.readOnlyAdditionalRoots = newReadOnlyAdditionalRoots
        if rootChanged || rootsChanged {
            clearFileCache()
        }
        if rootChanged {
            clearWorkspaceScopedState()
        }
        if let restriction = pathRestrictionRoot {
            let normalizedRestriction = Self.normalizedWorkspacePath(restriction)
            if Self.validateResolvedPath(normalizedRestriction, roots: [newRoot] + newAdditionalRoots) == nil {
                pathRestrictionRoot = normalizedRestriction
            } else {
                pathRestrictionRoot = nil
            }
        }
    }

    public func clearFileCache() {
        fileReadCache.removeAll()
        cacheHits = 0
    }

    private func clearWorkspaceScopedState() {
        changedFiles.removeAll()
        reviewedChanges = 0
        announcedFiles.removeAll()
        otherChangedPaths.removeAll()
        lastSeenContent.removeAll()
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

    /// After a file is modified, notify LSP and wait briefly for diagnostics.
    /// Uses async with a hard 1.5s timeout — fast enough to not feel slow, long enough
    /// for most LSP servers to respond with initial diagnostics.
    public func appendDiagnosticsAsync(to result: String, forFile path: String) async -> String {
        guard let lsp = lspManager else { return result }

        let resolved = resolvePath(path)
        let version = nextDocumentVersion(for: resolved)

        // Send the updated content to LSP
        if let content = try? String(contentsOfFile: resolved, encoding: .utf8) {
            await lsp.updateDocument(path: resolved, content: content, version: version)
            await lsp.diagnostics(path: resolved)
        }

        // Wait briefly for diagnostics to arrive (LSP publishes them asynchronously)
        // Poll up to 1.5s in 100ms intervals, reject stale diagnostics from older versions
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
            if let collected = currentDiagnostics(forFile: resolved),
               !collected.isEmpty,
               collected.first?.documentVersion == version {
                break
            }
        }

        return formatDiagnostics(result: result, forFile: resolved)
    }

    /// Synchronous variant — checks already-collected diagnostics without waiting.
    /// Use when LSP diagnostics may have arrived from a prior edit.
    public func appendDiagnostics(to result: String, forFile path: String) -> String {
        guard let lsp = lspManager else { return result }

        let resolved = resolvePath(path)

        // Compute the document version synchronously on the calling thread so
        // the detached task below captures only `Sendable` values (the LSP
        // manager, the version, the path) and never `self`. That also removes
        // a version-ordering race: previously each fire-and-forget task read
        // `nextDocumentVersion` whenever it happened to run, so overlapping
        // pushes could deliver versions out of order.
        let version = nextDocumentVersion(for: resolved)

        // Fire-and-forget: notify LSP about the change. `openDocument` is a
        // no-op once the document is already open, so on the 2nd+ edit it
        // would never push the new content and diagnostics would reflect the
        // stale server-side copy. Open (idempotent, ensures the server) *and*
        // send a versioned `didChange` so subsequent edits actually propagate.
        Task {
            if let content = try? String(contentsOfFile: resolved, encoding: .utf8) {
                await lsp.openDocument(path: resolved, content: content)
                await lsp.updateDocument(path: resolved, content: content, version: version)
                await lsp.diagnostics(path: resolved)
            }
        }

        return formatDiagnostics(result: result, forFile: resolved)
    }

    private func formatDiagnostics(result: String, forFile resolved: String) -> String {
        guard let collected = currentDiagnostics(forFile: resolved), !collected.isEmpty else {
            return result
        }

        let errors = collected.filter { $0.severity <= 2 } // errors + warnings
        guard !errors.isEmpty else { return result }

        var text = "\n\nLSP diagnostics (\(errors.count) issue\(errors.count == 1 ? "" : "s")):"
        for diag in errors.prefix(5) {
            let severity = diag.severity == 1 ? "error" : "warning"
            text += "\n  L\(diag.line + 1): \(severity): \(diag.message)"
        }
        if errors.count > 5 {
            text += "\n  ... and \(errors.count - 5) more"
        }
        collectedDiagnostics.removeValue(forKey: resolved)

        return result + text
    }

    private func currentDiagnostics(forFile path: String) -> [DiagnosticInfo]? {
        if let collected = collectedDiagnostics[path], !collected.isEmpty {
            return collected
        }
        guard let lsp = lspManager else {
            return nil
        }
        let version = documentVersions[path] ?? 1
        let diagnostics = lsp.diagnosticsForFile(path: path).map { diagnostic in
            DiagnosticInfo(
                line: diagnostic.range.start.line,
                severity: diagnostic.severity ?? 4,
                message: diagnostic.message,
                documentVersion: version
            )
        }
        guard !diagnostics.isEmpty else {
            return nil
        }
        collectedDiagnostics[path] = diagnostics
        diagnosticTimestamps[path] = Date()
        return diagnostics
    }

    /// Storage for diagnostics received from LSP. Keyed by absolute file path.
    public struct DiagnosticInfo {
        public let line: Int
        public let severity: Int // 1=error, 2=warning, 3=info, 4=hint
        public let message: String
        public let documentVersion: Int
    }

    /// Versioned diagnostic snapshot for a single file.
    public struct DiagnosticSnapshot {
        public let diagnostics: [DiagnosticInfo]
        public let documentVersion: Int
        public let timestamp: Date

        public var isStale: Bool {
            Date().timeIntervalSince(timestamp) > 10.0
        }

        public var issues: [DiagnosticInfo] {
            diagnostics.filter { $0.severity <= 2 }
        }
    }

    public var collectedDiagnostics: [String: [DiagnosticInfo]] = [:]

    /// Per-file document version counter, incremented on each open/update.
    public var documentVersions: [String: Int] = [:]

    /// Timestamps for when diagnostics were last received per file.
    private var diagnosticTimestamps: [String: Date] = [:]

    /// Increment and return the next document version for a file path.
    public func nextDocumentVersion(for path: String) -> Int {
        let version = (documentVersions[path] ?? 0) + 1
        documentVersions[path] = version
        return version
    }

    /// Diagnostic input from LSP callback (before version tagging).
    public struct RawDiagnostic {
        public let line: Int
        public let severity: Int
        public let message: String

        public init(line: Int, severity: Int, message: String) {
            self.line = line
            self.severity = severity
            self.message = message
        }
    }

    /// Call this from LSP diagnostics handler to feed diagnostics into the executor.
    public func receiveDiagnostics(forFile path: String, diagnostics: [RawDiagnostic]) {
        let version = documentVersions[path] ?? 1
        collectedDiagnostics[path] = diagnostics.map {
            DiagnosticInfo(line: $0.line, severity: $0.severity, message: $0.message, documentVersion: version)
        }
        diagnosticTimestamps[path] = Date()
    }

    /// Get a versioned snapshot of diagnostics for a file. Returns nil if no diagnostics collected.
    public func diagnosticSnapshot(for path: String) -> DiagnosticSnapshot? {
        guard let diags = collectedDiagnostics[path] else { return nil }
        return DiagnosticSnapshot(
            diagnostics: diags,
            documentVersion: documentVersions[path] ?? 0,
            timestamp: diagnosticTimestamps[path] ?? .distantPast
        )
    }

    // MARK: - Template Infrastructure

    /// Template discovery/validation infrastructure. Runtime tool behavior lives in Harn.
    public var templateLibrary: TemplateLibrary?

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
