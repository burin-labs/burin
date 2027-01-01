//
//  FileSystemModel.swift
//  burin
//
//  Dynamic file tree model that scans real directories
//

import Foundation
import SwiftUI
import AppKit
import Combine
import os
import BurinCore

private let fileSystemLogger = Logger(subsystem: "com.burin.code", category: "FileSystem")

@MainActor
class FileSystemModel: ObservableObject {
    typealias PreferredLandingScanner = @Sendable (String) -> String?
    typealias LandingSuggestionScanner = @Sendable (String, Set<String>, Set<String>, Int) -> [String]

    @Published var rootPath: String?
    @Published var workspace: Workspace?
    @Published private(set) var workspaceTrustLevel: WorkspaceTrustLevel = .untrusted
    @Published private(set) var focusedRootPath: String?
    @Published var rootNodes: [FileNode] = []
    @Published private(set) var fileTreeChangeSequence = 0
    private(set) var fileTreeChangedPaths: Set<String> = []
    private var cachedFileTreeRootSpellings: (root: String, spellings: [String])?
    @Published var projectName: String = String(localized: "No Project")
    @Published private(set) var expandedDirectoryPaths: Set<String> = []

    /// The quick-open file list for this window's project.
    let commandPaletteFiles = CommandPaletteFileStore()

    private let fm = FileManager.default
    private let workspaceTrustStore: WorkspaceTrustStore
    private var trustCancellable: AnyCancellable?
    private let workspaceTrustPrompt: WorkspaceTrustPrompting
    private let firstRunHost: FirstRunHost
    private let inheritWorktreeTrustOverride: Bool?
    private let usesDefaultWorkspaceTrustPrompt: Bool
    private var pendingFirstRunSetup: PendingFirstRunSetup?

    private struct PendingFirstRunSetup {
        let root: String
        let card: FirstRunSetupCard
        let trustPending: Bool
    }
    private let preferredLandingScanner: PreferredLandingScanner
    private let landingSuggestionScanner: LandingSuggestionScanner
    private var scanGeneration = 0 {
        didSet {
            // A newer tree state makes the in-flight walk useless. Stop its
            // filesystem work, not only its eventual publication.
            cancelActiveTreeWalk?()
            cancelActiveTreeWalk = nil
        }
    }
    private var cancelActiveTreeWalk: (() -> Void)?
    private var fileTreeWatcher: FileSystemWatcher?
    /// Builds the file-tree watcher for a root. Tests substitute a watcher over
    /// `ManualFileSystemEvents` so they do not wait on the OS event service.
    var makeFileTreeWatcher: (String) -> FileSystemWatcher = { root in
        // Harn writes path metadata below .harn as this tree loads captions.
        // Those hidden writes are not file-tree changes and must not cancel
        // the in-flight caption pass that produced them.
        FileSystemWatcher(
            path: root,
            excludedDirs: FileSystemWatcher.defaultExcludedDirs.union([".harn"]),
            debounceInterval: 0.35,
            includeDirectoryEvents: true
        )
    }
    private var pendingVisibleTreeRoot: String?
    private var pendingVisibleTreeRequests: [String: Bool] = [:]
    @Published private var pendingVisibleTreeScanGeneration: Int?

    var isScanningRoot: Bool {
        guard let root = fileTreeRootPath else { return false }
        return pendingVisibleTreeScanGeneration != nil && pendingVisibleTreeRequests[root] == true
    }

    /// Handle to the most recently spawned root-tree scan task. Tracking it lets
    /// callers (and tests) deterministically await the off-actor scan instead of
    /// polling `rootNodes`, which is set on the main actor only after the
    /// detached filesystem walk and its continuation have run. `nil` once no
    /// scan is in flight.
    private(set) var pendingScanTask: Task<Void, Never>?

    /// Strategy for moving a deleted item to the system Trash. Overridable so
    /// tests can avoid side-effects in the developer's real `~/.Trash`.
    var trashHandler: (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    // Directories/files to hide from the tree
    private let hiddenNames: Set<String> = [
        ".git", ".build", ".swiftpm", "DerivedData", "xcuserdata",
        ".DS_Store", "node_modules", ".env", "__pycache__", ".cache"
    ]
    private let landingTextExtensions: Set<String> = [
        "md", "markdown", "txt", "rst", "adoc",
        "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp",
        "js", "jsx", "ts", "tsx", "json", "yml", "yaml",
        "toml", "ini", "py", "rb", "go", "rs", "java", "kt",
        "sh", "zsh", "bash"
    ]

    init(
        workspaceTrustStore: WorkspaceTrustStore = .shared,
        workspaceTrustPrompt: WorkspaceTrustPrompting? = nil,
        firstRunHost: FirstRunHost? = nil,
        inheritWorktreeTrust: Bool? = nil,
        preferredLandingScanner: @escaping PreferredLandingScanner = { rootPath in
            ProjectLandingScan.preferredLandingFile(rootPath: rootPath, fm: .default)
        },
        landingSuggestionScanner: @escaping LandingSuggestionScanner = { rootPath, hiddenNames, allowedExtensions, limit in
            ProjectLandingScan.suggestions(
                rootPath: rootPath,
                fm: .default,
                hiddenNames: hiddenNames,
                allowedExtensions: allowedExtensions,
                limit: limit
            )
        }
    ) {
        self.workspaceTrustStore = workspaceTrustStore
        self.workspaceTrustPrompt = workspaceTrustPrompt ?? WorkspaceTrustAlertPrompt()
        self.firstRunHost = firstRunHost ?? .live
        self.inheritWorktreeTrustOverride = inheritWorktreeTrust
        self.usesDefaultWorkspaceTrustPrompt = workspaceTrustPrompt == nil
        self.preferredLandingScanner = preferredLandingScanner
        self.landingSuggestionScanner = landingSuggestionScanner
        trustCancellable = FolderTrustWatcher.shared.changes.sink { [weak self] in self?.followRecordedTrust() }
    }

    /// The terminal app, or another window, can change what was recorded.
    private func followRecordedTrust() {
        guard let rootPath else { return }
        let recorded = workspaceTrustStore.trustLevel(forProjectRoot: rootPath) ?? .untrusted
        if recorded != workspaceTrustLevel { workspaceTrustLevel = recorded }
    }

    /// Asked before another project replaces this one, with whether a reply
    /// being written goes on there.
    var mayLeaveProject: (_ keepsReply: Bool) -> Bool = { _ in true }

    func openFolderDialog() {
        if let url = Self.chooseFolder() { openFolder(at: url) }
    }

    /// Asks for a folder. Tests replace it.
    static var chooseFolder: () -> URL? = {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a project folder"

        return panel.runModal() == .OK ? panel.url : nil
    }

    @discardableResult
    func openFolder(at path: String) -> Bool {
        let standardizedPath = (path as NSString).standardizingPath
        let bookmarkData = RecentProjectsManager.shared.bookmarkData(for: standardizedPath)
        return openFolder(at: URL(fileURLWithPath: standardizedPath, isDirectory: true), bookmarkData: bookmarkData)
    }

    @discardableResult
    func openFolder(at url: URL, bookmarkData: Data? = nil) -> Bool {
        let grant = ProjectSecurityScopeManager.shared.prepareProjectURL(url, bookmarkData: bookmarkData)
        var opened = false
        defer {
            if !opened && grant.startedAccess {
                ProjectSecurityScopeManager.shared.stopAccessingProject(at: grant.url.path)
            }
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: grant.url.path, isDirectory: &isDirectory),
              isDirectory.boolValue, fm.isReadableFile(atPath: grant.url.path) else {
            NotificationManager.shared.addNotification(.error(
                "Could not open \(url.lastPathComponent)",
                detail: "Reconnect its storage or choose the folder again to restore access. Your recent-project history is preserved."
            ))
            return false
        }
        let workspace = Workspace(primaryPath: grant.url.path)
        let root = workspace.primary.path
        guard let trustLevel = resolveWorkspaceTrust(for: root) else { return false }
        if let rootPath, rootPath != root, !mayLeaveProject(false) {
            pendingFirstRunSetup = nil
            return false
        }

        expandedDirectoryPaths = []
        workspaceTrustLevel = trustLevel
        rootPath = root
        focusedRootPath = root
        self.workspace = workspace
        if grant.url.path != url.standardizedFileURL.path {
            RecentProjectsManager.shared.recordProject(
                path: root,
                name: workspace.primary.displayName,
                bookmarkData: grant.bookmarkData,
                replacingPath: url.path
            )
        }
        announceActiveProject(root)
        projectName = workspace.primary.displayName
        rootNodes = []  // Clear immediately; async scan fills it in
        refreshVisibleTree()
        Task {
            await self.refreshWorkspaceWorktrees(root: root)
        }
        opened = true
        askPendingFirstRunSetup()
        return true
    }

    /// The README-ish file to land on, or `nil` when the project has none.
    ///
    /// Enumerates the project root and stats every candidate, so it runs off
    /// the main actor alongside the other project-open scans (bc#6610).
    func preferredLandingFilePath() async -> String? {
        guard let rootPath else { return nil }
        let preferredLandingScanner = self.preferredLandingScanner
        return await Task.detached(priority: .userInitiated) {
            preferredLandingScanner(rootPath)
        }.value
    }

    /// Files worth offering on the project landing screen.
    ///
    /// A depth-4 walk that stats every text-ish file it finds, so it runs off
    /// the main actor rather than freezing the window on project open
    /// (bc#6610).
    func landingSuggestions(limit: Int = 3) async -> [String] {
        guard let rootPath else { return [] }
        let hiddenNames = self.hiddenNames
        let allowedExtensions = landingTextExtensions
        let landingSuggestionScanner = self.landingSuggestionScanner
        return await Task.detached(priority: .userInitiated) {
            landingSuggestionScanner(rootPath, hiddenNames, allowedExtensions, limit)
        }.value
    }

    /// Expand all parent directories to reveal and expand a directory in the sidebar tree.
    func revealDirectory(path: String) {
        if let containingRoot = workspaceRoot(containing: path), containingRoot != fileTreeRootPath {
            focusWorkspaceRoot(path: containingRoot)
        }
        guard let rootPath = fileTreeRootPath else { return }
        expandDirectories(leadingTo: path, includingLast: true, root: rootPath)
    }

    /// Expand all parent directories to reveal a file in the sidebar tree.
    /// Call this when opening a file from the agent or command palette.
    func revealFile(path: String) {
        if let containingRoot = workspaceRoot(containing: path), containingRoot != fileTreeRootPath {
            focusWorkspaceRoot(path: containingRoot)
        }
        guard let rootPath = fileTreeRootPath else { return }
        expandDirectories(leadingTo: path, includingLast: false, root: rootPath)
    }

    /// Expand each directory from the root down to `path`. Runs on every file
    /// selection, so it publishes only when something was collapsed.
    private func expandDirectories(leadingTo path: String, includingLast: Bool, root: String) {
        guard let relative = path.hasPrefix("/") ? FileTreePath.relative(path, to: root) : path else { return }
        var directories: [String] = []
        for component in relative.split(separator: "/") {
            directories.append(((directories.last ?? root) as NSString).appendingPathComponent(String(component)))
        }
        if !includingLast { directories = directories.dropLast() }

        // Nodes that have not loaded yet expand when the scan reaches them.
        let isNewExpansion = !expandedDirectoryPaths.isSuperset(of: directories)
        if isNewExpansion { expandedDirectoryPaths.formUnion(directories) }
        var nodes = rootNodes
        let didExpandNode = expandNodes(at: directories[...], in: &nodes)
        guard isNewExpansion || didExpandNode else { return }
        scanGeneration += 1
        if didExpandNode { rootNodes = nodes }
        if let loading = Self.loadingDirectory(along: directories[...], in: nodes) { loadDirectory(loading) }
    }

    private static func loadingDirectory(along directories: ArraySlice<String>, in nodes: [FileNode]) -> String? {
        guard let path = directories.first, let node = nodes.first(where: { $0.path == path }) else { return nil }
        return node.isLoadingChildren ? path : loadingDirectory(along: directories.dropFirst(), in: node.children ?? [])
    }

    /// Read a folder and the expanded folders below it off the main actor. A
    /// large folder takes several frames to read.
    private func loadDirectory(_ path: String) {
        guard let root = fileTreeRootPath else { return }
        if pendingVisibleTreeRoot != root {
            pendingVisibleTreeRoot = root
            pendingVisibleTreeRequests = [:]
        }
        pendingVisibleTreeRequests[path] = true
        refreshVisibleTree(changedPaths: [])
    }

    /// `directories` lists one path per level. A folder that was never read
    /// shows as loading. Returns whether a node changed.
    private func expandNodes(at directories: ArraySlice<String>, in nodes: inout [FileNode]) -> Bool {
        guard let path = directories.first,
              let index = nodes.firstIndex(where: { $0.path == path && $0.isDirectory }) else { return false }
        var didExpand = false
        if !nodes[index].isExpanded {
            nodes[index].isExpanded = true
            if nodes[index].children == nil {
                nodes[index].children = []
                nodes[index].isLoadingChildren = true
            }
            didExpand = true
        }
        guard nodes[index].children != nil else { return didExpand }
        return expandNodes(at: directories.dropFirst(), in: &nodes[index].children!) || didExpand
    }

    func toggleExpanded(node: FileNode) {
        // Work on a copy, then assign back to trigger @Published
        scanGeneration += 1
        var nodes = rootNodes
        let needsScan = findAndToggle(node: node, in: &nodes)
        rootNodes = nodes

        if let needsScan { loadDirectory(needsScan) }
    }

    /// Returns the path needing async scan, or nil if no scan needed.
    private func findAndToggle(node: FileNode, in nodes: inout [FileNode]) -> String? {
        for i in nodes.indices {
            if nodes[i].id == node.id {
                nodes[i].isExpanded.toggle()
                if nodes[i].isExpanded {
                    expandedDirectoryPaths.insert(nodes[i].path)
                } else {
                    expandedDirectoryPaths.remove(nodes[i].path)
                }
                if nodes[i].isExpanded && nodes[i].children == nil {
                    // Mark as expanded with empty children (loading state)
                    nodes[i].children = []
                    nodes[i].isLoadingChildren = true
                    return nodes[i].path
                }
                nodes[i].isLoadingChildren = false
                return nil
            }
            if nodes[i].children != nil {
                if let result = findAndToggle(node: node, in: &nodes[i].children!) {
                    return result
                }
            }
        }
        return nil
    }

    func scanDirectory(_ path: String, depth: Int) -> [FileNode] {
        Self.scanDirectorySync(
            path,
            depth: depth,
            fm: fm,
            hiddenNames: hiddenNames,
            expandedDirectoryPaths: expandedDirectoryPaths
        )
    }

    /// Nonisolated directory scanner for background use.
    nonisolated static func scanDirectorySync(
        _ path: String,
        depth: Int,
        fm: FileManager,
        hiddenNames: Set<String>,
        expandedDirectoryPaths: Set<String> = [],
        isCancelled: @Sendable () -> Bool = { false }
    ) -> [FileNode] {
        guard depth < 10, !isCancelled() else { return [] }
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            fileSystemLogger.error("Failed to scan directory \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return []
        }

        var nodes: [FileNode] = []
        for entry in entries {
            guard !isCancelled() else { return [] }
            guard !hiddenNames.contains(entry), !entry.hasPrefix(".") || entry == ".env.example" else { continue }

            let fullPath = (path as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fullPath, isDirectory: &isDir) else { continue }

            if isDir.boolValue {
                let shouldExpand = expandedDirectoryPaths.contains(fullPath)
                let children = shouldExpand
                    ? scanDirectorySync(
                        fullPath,
                        depth: depth + 1,
                        fm: fm,
                        hiddenNames: hiddenNames,
                        expandedDirectoryPaths: expandedDirectoryPaths,
                        isCancelled: isCancelled
                    )
                    : nil
                nodes.append(FileNode(
                    id: fullPath, name: entry, path: fullPath,
                    isDirectory: true, children: children, isExpanded: shouldExpand, isLoadingChildren: false
                ))
            } else {
                nodes.append(FileNode(
                    id: fullPath, name: entry, path: fullPath,
                    isDirectory: false, children: nil
                ))
            }
        }

        return nodes.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// Resolve a path relative to the project root
    func resolvePath(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        guard let root = rootPath else { return path }
        return (root as NSString).appendingPathComponent(path)
    }

    // MARK: - File Operations

    func createFile(named name: String, in directoryPath: String) -> Bool {
        let filePath = (directoryPath as NSString).appendingPathComponent(name)
        guard !fm.fileExists(atPath: filePath) else { return false }
        let success = fm.createFile(atPath: filePath, contents: nil)
        if success { refreshNode(at: directoryPath) }
        return success
    }

    func createFolder(named name: String, in directoryPath: String) -> Bool {
        let folderPath = (directoryPath as NSString).appendingPathComponent(name)
        guard !fm.fileExists(atPath: folderPath) else { return false }
        do {
            try fm.createDirectory(atPath: folderPath, withIntermediateDirectories: false)
            refreshNode(at: directoryPath)
            return true
        } catch { return false }
    }

    func deleteItem(at path: String) -> Bool {
        do {
            try trashHandler(URL(fileURLWithPath: path))
            let parent = (path as NSString).deletingLastPathComponent
            refreshNode(at: parent)
            return true
        } catch { return false }
    }

    func renameItem(at path: String, to newName: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        let newPath = (parent as NSString).appendingPathComponent(newName)
        guard !fm.fileExists(atPath: newPath) else { return nil }
        do {
            try fm.moveItem(atPath: path, toPath: newPath)
            refreshNode(at: parent)
            return newPath
        } catch { return nil }
    }

    func duplicateItem(at path: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension

        var copyName: String
        var copyPath: String
        var counter = 1
        repeat {
            copyName = ext.isEmpty ? "\(base) copy\(counter > 1 ? " \(counter)" : "")" :
                "\(base) copy\(counter > 1 ? " \(counter)" : "").\(ext)"
            copyPath = (parent as NSString).appendingPathComponent(copyName)
            counter += 1
        } while fm.fileExists(atPath: copyPath)

        do {
            try fm.copyItem(atPath: path, toPath: copyPath)
            refreshNode(at: parent)
            return copyPath
        } catch { return nil }
    }

    /// Refresh the children of a specific directory node
    private func refreshNode(at directoryPath: String) {
        func refresh(in nodes: inout [FileNode]) -> Bool {
            for i in nodes.indices {
                if nodes[i].path == directoryPath && nodes[i].isDirectory {
                    nodes[i].children = scanDirectory(directoryPath, depth: 0)
                    return true
                }
                if nodes[i].children != nil && refresh(in: &nodes[i].children!) {
                    return true
                }
            }
            return false
        }

        if directoryPath == fileTreeRootPath {
            rootNodes = scanDirectory(directoryPath, depth: 0)
        } else {
            _ = refresh(in: &rootNodes)
        }
    }

    func refreshDirectory(path: String) {
        refreshNode(at: path)
    }

    func fileTreeChangeSnapshot(for root: String?) -> (sequence: Int, paths: Set<String>) {
        guard let root else { return (fileTreeChangeSequence, []) }
        guard !fileTreeChangedPaths.isEmpty else { return (fileTreeChangeSequence, []) }
        let spellings: [String]
        if let cached = cachedFileTreeRootSpellings, cached.root == root {
            spellings = cached.spellings
        } else {
            spellings = FileTreePath.rootSpellings(for: root)
            cachedFileTreeRootSpellings = (root, spellings)
        }
        return (
            fileTreeChangeSequence,
            Set(fileTreeChangedPaths.filter { rawPath in
                let path = (rawPath as NSString).standardizingPath
                return spellings.contains { FileTreePath.isWithin(path, root: $0) }
            })
        )
    }

    func acknowledgeFileTreeChanges(through sequence: Int, paths: Set<String>) {
        guard fileTreeChangeSequence == sequence else { return }
        fileTreeChangedPaths.subtract(paths)
    }

    func recordFileTreeChanges(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        fileTreeChangedPaths.formUnion(paths)
        fileTreeChangeSequence += 1
    }

    /// Keep the visible tree current when another process edits the project.
    /// The watcher is active only while the Files sidebar is on screen.
    func startWatchingFileTree() {
        stopWatchingFileTree()
        guard let root = fileTreeRootPath else { return }

        let watcher = makeFileTreeWatcher(root)
        watcher.onChange = { [weak self] paths in
            guard !paths.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.fileTreeRootPath == root else { return }
                self.recordFileTreeChanges(paths)
                self.refreshVisibleTree(changedPaths: paths)
            }
        }
        watcher.start()
        if !watcher.isWatching {
            fileSystemLogger.error("File tree watcher could not start for \(root, privacy: .private(mask: .hash))")
        }
        fileTreeWatcher = watcher

        // Reconcile after attaching the watcher. Its event cursor starts now,
        // so an earlier root walk can miss a file created just before start().
        // The latest-wins scan cancels that older walk without blocking the UI.
        refreshVisibleTree()
    }

    func stopWatchingFileTree() {
        fileTreeWatcher?.stop()
        fileTreeWatcher = nil
    }
}

extension FileSystemModel {
    /// A watcher batch already names the affected paths. Keep unrelated expanded
    /// branches intact instead of walking the whole visible tree after each edit.
    /// A directory event may mean an FSEvents overflow, so that subtree still
    /// gets a recursive scan; a plain file edit needs no directory read at all.
    func refreshVisibleTree(changedPaths: [String]? = nil) {
        guard let root = fileTreeRootPath else { return }
        if pendingVisibleTreeRoot != root {
            pendingVisibleTreeRoot = root
            pendingVisibleTreeRequests = [:]
        }
        // A loading root has no visible nodes to patch. Reconcile it off the
        // main actor instead of statting every path in a large watcher batch.
        let incoming = isScanningRoot
            ? [root: true]
            : changedPaths.map { directoriesToRefresh(for: $0, root: root) } ?? [root: true]
        for (path, recursive) in incoming {
            pendingVisibleTreeRequests[path] = recursive || pendingVisibleTreeRequests[path] == true
        }
        guard !pendingVisibleTreeRequests.isEmpty else { return }
        let scans = coalescedDirectoryRequests(pendingVisibleTreeRequests)
        scanGeneration += 1
        let generation = scanGeneration
        pendingVisibleTreeScanGeneration = generation
        let hiddenNames = self.hiddenNames
        let expandedDirectoryPaths = self.expandedDirectoryPaths
        // Someone is waiting on an opening sidebar or a folder just expanded.
        let priority: TaskPriority = scans.values.contains(true) ? .userInitiated : .utility
        let walk = Task.detached(priority: priority) {
            scans.map { path, recursive in
                (
                    path,
                    recursive,
                    FileSystemModel.scanDirectorySync(
                        path,
                        depth: 0,
                        fm: .default,
                        hiddenNames: hiddenNames,
                        expandedDirectoryPaths: recursive ? expandedDirectoryPaths : [],
                        isCancelled: { Task<Never, Never>.isCancelled }
                    )
                )
            }
        }
        cancelActiveTreeWalk = { walk.cancel() }
        pendingScanTask = Task {
            let results = await walk.value
            // Only a generation change cancels a walk, so a cancelled walk's
            // partial result always fails this guard.
            guard self.fileTreeRootPath == root, self.scanGeneration == generation else {
                // A UI expansion can supersede this scan without scheduling
                // another watcher scan. Keep its dirty directories until one
                // actually applies, including changes from earlier batches.
                if self.fileTreeRootPath == root,
                   self.pendingVisibleTreeScanGeneration == generation {
                    self.refreshVisibleTree(changedPaths: [])
                }
                return
            }
            var nodes = self.rootNodes
            for (path, recursive, children) in results.sorted(by: { $0.0.count < $1.0.count }) {
                if path == root {
                    nodes = recursive ? children : Self.preservingLoadedChildren(children, from: nodes)
                } else {
                    self.replaceChildren(
                        at: path,
                        with: children,
                        preservingLoadedChildren: !recursive,
                        in: &nodes
                    )
                }
            }
            if self.rootNodes != nodes { self.rootNodes = nodes }
            self.pendingVisibleTreeRequests = [:]
            self.pendingVisibleTreeScanGeneration = nil
            self.cancelActiveTreeWalk = nil
            self.pendingScanTask = nil
        }
    }

    private func directoriesToRefresh(for paths: [String], root: String) -> [String: Bool] {
        let spellings: [String]
        if let cached = cachedFileTreeRootSpellings, cached.root == root {
            spellings = cached.spellings
        } else {
            spellings = FileTreePath.rootSpellings(for: root)
            cachedFileTreeRootSpellings = (root, spellings)
        }

        let logicalPaths = paths.compactMap { rawPath -> String? in
            let physical = (rawPath as NSString).standardizingPath
            guard let relative = spellings.lazy.compactMap({ spelling -> String? in
                if physical == spelling { return "" }
                return FileTreePath.relative(physical, to: spelling)
            }).first else { return nil }
            return relative.isEmpty ? root : (root as NSString).appendingPathComponent(relative)
        }.sorted()

        if logicalPaths.contains(root) { return [root: true] }

        var requests: [String: Bool] = [:]
        var reportedDirectory: String?
        for path in logicalPaths {
            // FSEvents overflow includes the affected directory and every
            // surviving file below it. Process the ancestor first, then skip
            // its descendants before they can trigger thousands of main-actor
            // stats and repeated visible-tree searches.
            if let reportedDirectory, FileTreePath.isWithin(path, root: reportedDirectory) {
                continue
            }

            var isDirectory: ObjCBool = false
            let exists = fm.fileExists(atPath: path, isDirectory: &isDirectory)
            if exists && !isDirectory.boolValue && containsFile(at: path, in: rootNodes) {
                continue
            }
            let parent = (path as NSString).deletingLastPathComponent
            requests[parent] = requests[parent] ?? false
            if exists && isDirectory.boolValue {
                reportedDirectory = path
                if expandedDirectoryPaths.contains(path) { requests[path] = true }
            }
        }

        return coalescedDirectoryRequests(requests)
    }

    private func coalescedDirectoryRequests(_ requests: [String: Bool]) -> [String: Bool] {
        // A recursive scan supersedes every request below it. For normal
        // parent updates, shallow scans preserve their loaded descendants.
        requests.filter { path, _ in
            !requests.contains { ancestor, recursive in
                recursive && ancestor != path && FileTreePath.isWithin(path, root: ancestor)
            }
        }
    }

    private func containsFile(at path: String, in nodes: [FileNode]) -> Bool {
        for node in nodes {
            if node.path == path { return !node.isDirectory }
            if FileTreePath.isWithin(path, root: node.path),
               let children = node.children,
               containsFile(at: path, in: children) { return true }
        }
        return false
    }

    private static func preservingLoadedChildren(_ fresh: [FileNode], from old: [FileNode]) -> [FileNode] {
        let oldByPath = Dictionary(uniqueKeysWithValues: old.map { ($0.path, $0) })
        return fresh.map { node in
            guard node.isDirectory, let previous = oldByPath[node.path] else { return node }
            var retained = node
            retained.isExpanded = previous.isExpanded
            retained.isLoadingChildren = previous.isLoadingChildren
            retained.children = previous.children
            return retained
        }
    }

    @discardableResult
    private func replaceChildren(
        at path: String,
        with children: [FileNode],
        preservingLoadedChildren: Bool,
        in nodes: inout [FileNode]
    ) -> Bool {
        for index in nodes.indices {
            if nodes[index].path == path && nodes[index].isDirectory {
                nodes[index].children = preservingLoadedChildren
                    ? Self.preservingLoadedChildren(children, from: nodes[index].children ?? [])
                    : children
                nodes[index].isLoadingChildren = false
                return true
            }
            if FileTreePath.isWithin(path, root: nodes[index].path),
               nodes[index].children != nil,
               replaceChildren(
                    at: path,
                    with: children,
                    preservingLoadedChildren: preservingLoadedChildren,
                    in: &nodes[index].children!
               ) { return true }
        }
        return false
    }

    func restoreExpandedDirectories(_ paths: [String]?) {
        expandedDirectoryPaths = Set(paths ?? [])
        // Walk off the main actor. Saved expansions can span thousands of
        // entries, and the current nodes stay on screen until the walk lands.
        refreshVisibleTree()
    }

}

extension FileSystemModel {
    var fileTreeRootPath: String? {
        focusedRootPath ?? rootPath
    }

    var focusedRootDisplayName: String {
        guard let path = fileTreeRootPath else { return projectName }
        if workspace?.primary.path == path {
            return workspace?.primary.displayName ?? projectName
        }
        return URL(fileURLWithPath: path, isDirectory: true).lastPathComponent.trimmedNonEmpty ?? path
    }

    func focusWorkspaceRoot(path: String) {
        let root = (path as NSString).standardizingPath
        guard workspace?.allRootPaths.contains(root) == true else { return }
        guard focusedRootPath != root else { return }
        focusedRootPath = root
        rootNodes = []
        refreshVisibleTree()
    }

    /// Await the tree scan until no newer one has replaced it. A scan that a
    /// UI expansion superseded reschedules itself, so one await is not enough.
    /// Deterministic alternative to polling `rootNodes` from a test.
    func awaitPendingScan() async {
        while let task = pendingScanTask {
            await task.value
            if pendingScanTask == task { return }
        }
    }

    private func workspaceRoot(containing path: String) -> String? {
        let normalized = (path as NSString).standardizingPath
        return workspace?.allRootPaths
            .filter { root in normalized == root || normalized.hasPrefix(root + "/") }
            .max { lhs, rhs in lhs.count < rhs.count }
    }
}

extension FileSystemModel {
    /// Broadcast that `root` is the active project. App-level services (the
    /// feature-flag refresher) observe `.projectDidOpen` to re-evaluate against
    /// the live project instead of a stale/null one — without this, switching
    /// from project A to B leaves B reading A's (or project-less) flag context.
    func announceActiveProject(_ root: String) {
        NotificationCenter.default.post(
            name: .projectDidOpen,
            object: nil,
            userInfo: ["projectPath": root]
        )
    }

    @discardableResult
    func reanchorWorkspace(to path: String, keepsReply: Bool) -> WorkspaceReanchorChange {
        guard var workspace else { return .missingWorkspace }
        let standardizedPath = (path as NSString).standardizingPath
        guard !standardizedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalidPath
        }
        guard standardizedPath != workspace.primary.path else {
            return .alreadyPrimary
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: standardizedPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .invalidPath
        }

        let bookmarkData = RecentProjectsManager.shared.bookmarkData(for: standardizedPath)
        let grant = ProjectSecurityScopeManager.shared.prepareProjectURL(
            URL(fileURLWithPath: standardizedPath, isDirectory: true),
            bookmarkData: bookmarkData
        )
        var reanchored = false
        defer {
            if !reanchored && grant.startedAccess {
                ProjectSecurityScopeManager.shared.stopAccessingProject(at: grant.url.path)
            }
        }
        let root = grant.url.path
        guard let trustLevel = resolveWorkspaceTrust(for: root) else { return .invalidPath }

        let change = workspace.reanchorPrimary(path: root)
        guard change.didChange else {
            pendingFirstRunSetup = nil
            return change
        }
        guard mayLeaveProject(keepsReply) else {
            pendingFirstRunSetup = nil
            return .cancelled
        }

        expandedDirectoryPaths = []
        workspaceTrustLevel = trustLevel
        rootPath = root
        focusedRootPath = root
        self.workspace = workspace
        if root != standardizedPath {
            RecentProjectsManager.shared.recordProject(
                path: root,
                name: workspace.primary.displayName,
                bookmarkData: grant.bookmarkData,
                replacingPath: standardizedPath
            )
        }
        announceActiveProject(root)
        projectName = workspace.primary.displayName
        rootNodes = []
        refreshVisibleTree()
        Task {
            await self.refreshWorkspaceWorktrees(root: root)
        }
        reanchored = true
        askPendingFirstRunSetup()
        return change
    }

    func updateWorkspaceWorktrees(_ worktrees: [Worktree]) {
        guard var workspace, workspace.worktrees != worktrees else { return }
        workspace.worktrees = worktrees
        self.workspace = workspace
    }

    func refreshWorkspaceWorktrees() {
        guard let rootPath else { return }
        Task {
            await refreshWorkspaceWorktrees(root: rootPath)
        }
    }

    private func refreshWorkspaceWorktrees(root: String) async {
        let service = GitService()
        let worktrees = await service.listWorktrees(at: root).map(Worktree.init)
        guard rootPath == root else { return }
        updateWorkspaceWorktrees(worktrees)
    }

    func trustCurrentWorkspace() {
        guard let rootPath else { return }
        guard let recorded = workspaceTrustStore.setTrustLevel(.trusted, forProjectRoot: rootPath) else { return }
        workspaceTrustLevel = recorded.trustLevel
    }

    /// Trust for `root` now. When the shared first-run card is due it is queued
    /// for `askPendingFirstRunSetup`, and the folder opens read-only meanwhile.
    private func resolveWorkspaceTrust(for root: String) -> WorkspaceTrustLevel? {
        var known = workspaceTrustStore.trustLevel(forProjectRoot: root)
        if known == nil, let inherited = workspaceTrustStore.recordDiscoveredWorktreeTrust(
            forProjectRoot: root,
            enabled: inheritWorktreeTrustOverride ?? PermissionsSettings.load().inheritWorktreeTrust
        ) {
            known = inherited.trustLevel
        }
        // Automation has no operator to answer the modal card. Shell-only
        // automation stays untrusted (as XCTest); prompt smoke needs trust.
        if (Self.isRunningUnderXCTest || EditorAutomationSettings.isEnabled) && usesDefaultWorkspaceTrustPrompt {
            if let known { return known }
            if EditorAutomationSettings.isEnabled,
               EditorAutomationSettings.prompt != nil || StudioReplayAutomation.recordsRun {
                // Recorded, so the agent's policy reads the same trust the window shows.
                workspaceTrustStore.setTrustLevel(.trusted, forProjectRoot: root)
                return .trusted
            }
            return .untrusted
        }
        guard let card = FirstRunSetupCard.card(
            trustPending: known == nil,
            hostedCredential: firstRunHost.hostedCredential(),
            destinationSaved: firstRunHost.destinationSaved()
        ) else { return known }
        // The folder opens now, read-only until answered, and the card is asked
        // once it is on screen. A modal card asked here blocked the window's
        // first paint, the integrated terminal included, until it was answered.
        pendingFirstRunSetup = PendingFirstRunSetup(root: root, card: card, trustPending: known == nil)
        return known ?? .untrusted
    }

    /// Ask the card `resolveWorkspaceTrust` deferred, without blocking the app.
    /// Dismissing it records nothing: the folder stays as it opened and the
    /// card is asked again next time.
    private func askPendingFirstRunSetup() {
        guard let pending = pendingFirstRunSetup else { return }
        pendingFirstRunSetup = nil
        workspaceTrustPrompt.presentFirstRunSetup(projectRoot: pending.root, card: pending.card) { [weak self] choice in
            guard let self, let choice else { return }
            if let destination = choice.destination { self.firstRunHost.saveDestination(destination) }
            guard pending.trustPending else { return }
            let decision: WorkspaceTrustLevel = choice.trust ? .trusted : .untrusted
            let recorded = self.workspaceTrustStore.setTrustLevel(decision, forProjectRoot: pending.root)
            if let recorded, self.rootPath == pending.root {
                self.workspaceTrustLevel = recorded.trustLevel
            }
        }
    }

    private static var isRunningUnderXCTest: Bool {
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        if NSClassFromString("XCTest.XCTestCase") != nil || NSClassFromString("XCTestCase") != nil {
            return true
        }
        return ProcessInfo.processInfo.processName.hasSuffix("Tests")
    }
}
