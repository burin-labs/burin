//
//  CommandPaletteState.swift
//  burin
//
//  What the command palette shows, and the project file list behind it.
//

import BurinCore
import Foundation

// MARK: - Project files

/// One project's file list, kept between palette openings.
///
/// Reopening the palette reuses the list unless something under the root has
/// changed since it was read. A change while the palette is open updates it.
@MainActor
final class CommandPaletteFileStore {
    private(set) var index: CommandPaletteFileIndex?

    /// Builds the watcher for a root. Tests substitute `ManualFileSystemEvents`.
    var makeWatcher: (String) -> FileSystemWatcher = { root in
        FileSystemWatcher(path: root, excludedDirs: defaultHiddenNames, debounceInterval: 0.1)
    }

    private var root: String?
    private var watcher: FileSystemWatcher?
    private var walk: Task<Void, Never>?
    private var onUpdate: (() -> Void)?
    /// A reported change that the current list may not include.
    private var hasUnreadChange = false
    /// The watcher's raw event count when the current list was started. The
    /// count moves before filtering and batching, so it also covers changes the
    /// watcher has not reported yet.
    private var eventsBeforeWalk: UInt64 = 0
    private var followedDirectoryLink = false

    /// Start serving `root`. `onUpdate` runs each time a new list is ready.
    func open(root: String, onUpdate: @escaping () -> Void) {
        if self.root != root { reset(to: root) }
        self.onUpdate = onUpdate
        if index == nil || !isKnownCurrent { startWalk() }
    }

    func close() {
        onUpdate = nil
    }

    /// Whether the project is being read from disk.
    var isReading: Bool { walk != nil }

    private var isKnownCurrent: Bool {
        guard let watcher, watcher.isWatching, !followedDirectoryLink else { return false }
        return !hasUnreadChange && watcher.rawEventBatches == eventsBeforeWalk
    }

    private func reset(to root: String) {
        walk?.cancel()
        walk = nil
        index = nil
        self.root = root
        // Event paths are physical, so watch the physical root.
        let watcher = makeWatcher(FileTreePath.rootSpellings(for: root).last ?? root)
        watcher.onChange = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.root == root else { return }
                self.hasUnreadChange = true
                if self.onUpdate != nil { self.startWalk() }
            }
        }
        // Attach before the first walk, so no change falls between the two.
        watcher.start()
        self.watcher = watcher
    }

    /// One walk at a time. A change during a walk starts another after it.
    private func startWalk() {
        guard walk == nil, let root else { return }
        hasUnreadChange = false
        eventsBeforeWalk = watcher?.rawEventBatches ?? 0
        let current = index
        walk = Task { [weak self] in
            let (listing, index) = await Task.detached(priority: .userInitiated) {
                let listing = listProjectFiles(from: root)
                let isUnchanged = listing.files == current?.files
                return (listing, isUnchanged ? nil : CommandPaletteFileIndex(rootPath: root, files: listing.files))
            }.value
            guard let self, !Task.isCancelled else { return }
            self.walk = nil
            self.followedDirectoryLink = listing.followedDirectoryLink
            if let index {
                self.index = index
                self.onUpdate?()
            }
            if self.hasUnreadChange, self.onUpdate != nil { self.startWalk() }
        }
    }
}

// MARK: - View Model

/// State holder for the command palette. Using an `ObservableObject` (rather
/// than bare `@State` on the View struct) ensures every read in the body —
/// including those reached through helper computed properties — goes through
/// the same published storage, so SwiftUI's dependency tracking picks them
/// up and re-renders on change. A previous iteration used View-struct proxy
/// computed properties, which SwiftUI's tracker does not follow through into
/// the underlying `@Published`, causing subviews to render stale data.
///
/// Files are ranked off the main actor. Each request replaces the one before
/// it, and only the latest may publish.
@MainActor
final class CommandPaletteState: ObservableObject {
    @Published private(set) var searchText: String = ""
    @Published private(set) var fileResults: [FuzzyMatch] = []
    @Published private(set) var recentFilePaths: Set<String> = []
    @Published private(set) var selectedIndex: Int = 0

    let maxResults = 25

    private var files: CommandPaletteFileStore?
    private var ranking: Task<Void, Never>?
    /// The text that `fileResults` answers.
    private var rankedText: String?
    /// Return was pressed before the results for the current text were ready.
    private var pendingOpen: ((FuzzyMatch) -> Void)?

    /// Whether `fileResults` still answers earlier text.
    var isFileResultsPending: Bool { files != nil && rankedText != searchText }

    func open(rootPath: String?, files: CommandPaletteFileStore) {
        guard let rootPath else { return }
        self.files = files
        files.open(root: rootPath) { [weak self] in self?.rank() }
        updateQuery("")
    }

    func close() {
        ranking?.cancel()
        ranking = nil
        pendingOpen = nil
        files?.close()
        files = nil
        searchText = ""
    }

    func updateQuery(_ newValue: String) {
        pendingOpen = nil
        searchText = newValue
        selectedIndex = 0
        rank()
    }

    /// Move the selection within `count` rows.
    func moveSelection(by delta: Int, count: Int) {
        guard count > 0 else { return }
        selectedIndex = max(0, min(count - 1, selectedIndex + delta))
    }

    /// Open the selected file for the text as typed, waiting for its results if
    /// they are not ready. Typing again withdraws the request.
    func openSelectedFile(_ open: @escaping (FuzzyMatch) -> Void) {
        guard !isFileResultsPending else {
            pendingOpen = open
            return
        }
        guard selectedIndex < fileResults.count else { return }
        open(fileResults[selectedIndex])
    }

    private func rank() {
        ranking?.cancel()
        guard let index = files?.index else { return }
        let text = searchText
        let recents = EditorStateProvider.shared.recentlyOpenedFiles
        ranking = Task.detached(priority: .userInitiated) { [weak self, maxResults] in
            let ranked = computeCommandPaletteFileResults(
                query: text, index: index, recentlyOpenedFiles: recents, maxResults: maxResults
            )
            await self?.publish(ranked.results, recentPaths: ranked.recentPaths, for: text)
        }
    }

    private func publish(_ results: [FuzzyMatch], recentPaths: Set<String>, for text: String) {
        // A later request cancels this task on the main actor, before it can
        // publish here.
        guard !Task.isCancelled else { return }
        // A changed file list keeps the row the user moved to.
        if text == rankedText, selectedIndex > 0, selectedIndex < fileResults.count,
           let moved = results.firstIndex(where: { $0.path == fileResults[selectedIndex].path }) {
            selectedIndex = moved
        }
        rankedText = text
        fileResults = results
        recentFilePaths = recentPaths
        selectedIndex = max(0, min(selectedIndex, results.count - 1))
        if let pendingOpen {
            self.pendingOpen = nil
            openSelectedFile(pendingOpen)
        }
    }
}
