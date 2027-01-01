//
//  MetadataManager.swift
//  BurinCore
//
//  Central coordinator for project metadata. Handles:
//  - File change events → two-tier invalidation → selective re-enrichment
//  - Harn builtin access (metadata_set, metadata_get, metadata_query)
//  - Structure vs content hash tracking for cost-efficient updates
//
//  Works identically in IDE and CLI via the MetadataEventSource protocol.
//  IDE provides FSEvents-based file watching; CLI provides on-demand scanning.
//

import Foundation
import Crypto

private let logger = BurinLogger(subsystem: "com.burin.code", category: "MetadataManager")

// MARK: - Event source protocol

/// Abstraction over file change events. IDE implements via FileSystemWatcher;
/// CLI implements via on-demand scan comparison.
public protocol MetadataEventSource: AnyObject {
    /// Register a handler for batched file change events.
    /// Paths are relative to project root.
    func onFileChanges(_ handler: @escaping ([String]) -> Void)
}

// MARK: - Change tier

/// Two-tier update system to minimize LLM cost.
///
/// **Tier 1 (deterministic)**: A cached hash snapshot is stale and the next
///   refresh pass should reload deterministic scanner facts. This is free.
///
/// **Tier 2 (LLM enrichment)**: Directory content changed. Same-file edits can
///   alter conventions, commands, imports, and representative samples without
///   changing the file list, so content-hash drift is treated as Tier 2 stale
///   until the deferred librarian pass refreshes downstream artifacts.
public enum MetadataChangeTier: Int, Comparable {
    /// No change detected.
    case none = 0
    /// File list changed — re-run deterministic extraction (free).
    case structure = 1
    /// Content changed significantly — re-run LLM enrichment (costs money).
    case content = 2

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

// MARK: - MetadataManager

/// Central coordinator for a project's metadata lifecycle.
/// One instance per project root (CLI creates one; IDE creates one per open project).
public final class MetadataManager: Sendable {
    public let projectRoot: String

    private let debounceQueue = DispatchQueue(label: "com.burin.metadata-manager")

    /// All mutable state, serialized through a single non-reentrant lock so
    /// concurrent enrichment tasks (from `parallel settle` in enrich.harn)
    /// don't corrupt the entries dict and the staleTier sets stay consistent.
    private struct State {
        var store: DirectoryMetadataStore
        var eventSource: MetadataEventSource?
        var pendingChanges: Set<String> = []
        var debounceTimer: DispatchSourceTimer?
        var debounceInterval: TimeInterval = 2.0
        var staleTier1: Set<String> = []
        var staleTier2: Set<String> = []
        var onMetadataChanged: ((String, String) -> Void)?
    }
    private let state: MutexBox<State>

    /// How long to wait after the last file change before processing.
    public var debounceInterval: TimeInterval {
        get { state.withLock { $0.debounceInterval } }
        set { state.withLock { $0.debounceInterval = newValue } }
    }

    /// Directories that need Tier 1 (deterministic) re-extraction.
    public var staleTier1: Set<String> { state.withLock { $0.staleTier1 } }
    /// Directories that need Tier 2 (LLM) re-enrichment.
    public var staleTier2: Set<String> { state.withLock { $0.staleTier2 } }

    /// Called when metadata changes (after re-extraction or enrichment).
    /// Parameters: (directory, namespace, oldValue, newValue).
    public var onMetadataChanged: ((String, String) -> Void)? {
        get { state.withLock { $0.onMetadataChanged } }
        set { state.withLock { $0.onMetadataChanged = newValue } }
    }

    public init(projectRoot: String) {
        self.projectRoot = projectRoot
        let loaded = DirectoryMetadataStore.load(from: projectRoot) ?? DirectoryMetadataStore()
        self.state = MutexBox(initialState: State(store: loaded))
    }

    // MARK: - Event source binding

    /// Attach a file change event source (IDE file watcher or CLI scanner).
    public func bind(eventSource: MetadataEventSource) {
        state.withLock { $0.eventSource = eventSource }
        eventSource.onFileChanges { [weak self] paths in
            self?.fileDidChange(paths: paths)
        }
    }

    // MARK: - File change handling

    /// Called when files change. Debounces rapid changes, then classifies
    /// each affected directory into Tier 1 or Tier 2 staleness.
    public func fileDidChange(paths: [String]) {
        debounceQueue.async { [weak self] in
            guard let self else { return }
            self.state.withLock { st in
                for path in paths {
                    let dir = (path as NSString).deletingLastPathComponent
                    st.pendingChanges.insert(self.relativize(dir))
                }
            }
            self.resetDebounceTimer()
        }
    }

    private func resetDebounceTimer() {
        state.withLock { st in
            st.debounceTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: debounceQueue)
            timer.schedule(deadline: .now() + st.debounceInterval)
            timer.setEventHandler { [weak self] in
                self?.processPendingChanges()
            }
            timer.resume()
            st.debounceTimer = timer
        }
    }

    private func processPendingChanges() {
        let dirs = state.withLock { st -> Set<String> in
            let drained = st.pendingChanges
            st.pendingChanges.removeAll()
            return drained
        }

        var newTier1: Set<String> = []
        var newTier2: Set<String> = []
        for dir in dirs {
            let tier = classifyChange(directory: dir)
            switch tier {
            case .structure, .content:
                newTier1.insert(dir)
                logger.info("Tier 1 stale: \(dir)")
                if tier == .content {
                    newTier2.insert(dir)
                    logger.info("Tier 2 stale: \(dir)")
                }
            case .none:
                break
            }
        }

        let (firstStale, callback) = state.withLock { st -> (String?, ((String, String) -> Void)?) in
            st.staleTier1.formUnion(newTier1)
            st.staleTier2.formUnion(newTier2)
            return (st.staleTier1.first, st.onMetadataChanged)
        }
        if let firstStale {
            callback?(firstStale, "structure")
        }
    }

    // MARK: - Change classification

    /// Compare current directory state against stored hashes to determine change tier.
    public func classifyChange(directory: String) -> MetadataChangeTier {
        let absDir = directory == "." || directory.isEmpty
            ? projectRoot
            : (projectRoot as NSString).appendingPathComponent(directory)

        let resolved = state.withLock { $0.store.resolve(directory: directory) }
        let currentStructure = Self.computeStructureHash(directory: absDir)
        let currentContent = Self.computeContentHash(directory: absDir)

        if resolved.structureHash != currentStructure {
            return .content  // Structure changed → both tiers need update
        }
        if resolved.contentHash != currentContent { return .content }
        return .none
    }

    // MARK: - Hash refresh

    /// Refresh stored hash snapshots for stale directories. Deterministic
    /// symbol/import/fact extraction is owned by the Harn scanner refresh path;
    /// this method only advances the hash baseline after that refresh has run.
    public func refreshStaleHashes() {
        let dirs = state.withLock { st -> Set<String> in
            let drained = st.staleTier1
            st.staleTier1.removeAll()
            return drained
        }
        refreshHashes(for: dirs)
    }

    func refreshHashes(for dirs: Set<String>) {
        var removals: Set<String> = []
        var updates: [String: (structure: String, content: String)] = [:]
        for dir in dirs {
            let absDir = dir == "." || dir.isEmpty
                ? projectRoot
                : (projectRoot as NSString).appendingPathComponent(dir)

            if !Self.isExistingDirectory(absDir) {
                removals.insert(dir)
            } else {
                updates[dir] = (Self.computeStructureHash(directory: absDir),
                                Self.computeContentHash(directory: absDir))
            }
        }

        state.withLock { st in
            for dir in removals {
                st.store.entries.removeValue(forKey: dir)
                let descendantPrefix = dir == "." || dir.isEmpty ? "" : dir + "/"
                if !descendantPrefix.isEmpty {
                    for key in st.store.entries.keys.filter({ $0.hasPrefix(descendantPrefix) }) {
                        st.store.entries.removeValue(forKey: key)
                    }
                }
            }
            for (dir, hashes) in updates {
                var meta = st.store.entries[dir] ?? DirectoryMetadata()
                meta.structureHash = hashes.structure
                meta.contentHash = hashes.content
                st.store.entries[dir] = meta
            }
        }
        // A failed save is part of the next one, and the hashes can be computed again.
        try? save()
        MetadataStorage.shared.invalidate(projectRoot: projectRoot)
    }

    /// Check if a directory needs Tier 2 (LLM) enrichment.
    public func needsEnrichment(directory: String) -> Bool {
        state.withLock { $0.staleTier2.contains(directory) || $0.store.resolve(directory: directory).enrichedAt == nil }
    }

    /// Mark a directory as enriched (call after LLM enrichment completes).
    public func markEnriched(directory: String) {
        state.withLock { st in
            st.staleTier2.remove(directory)
            var meta = st.store.entries[directory] ?? DirectoryMetadata()
            meta.enrichedAt = Date()
            st.store.entries[directory] = meta
        }
    }

    // MARK: - Harn builtin interface

    /// Set metadata from a Harn pipeline. The primary write path for enrichment.
    /// Thread-safe — concurrent `parallel settle` in enrich.harn calls this.
    public func set(directory: String, namespace: String, data: [String: MetadataValue]) {
        state.withLock { st in
            var meta = st.store.entries[directory] ?? DirectoryMetadata()
            meta.setNamespace(namespace, data)
            st.store.entries[directory] = meta
        }
    }

    /// Get resolved metadata for a directory + namespace (with inheritance).
    public func get(directory: String, namespace: String) -> [String: MetadataValue]? {
        state.withLock { $0.store.resolve(directory: directory).namespace(namespace) }
    }

    /// Get a single value from resolved metadata.
    public func get(directory: String, namespace: String, key: String) -> MetadataValue? {
        state.withLock { $0.store.resolve(directory: directory).get(namespace, key) }
    }

    /// Query all directories that have data in a given namespace.
    public func query(namespace: String) -> [(directory: String, data: [String: MetadataValue])] {
        state.withLock { st in
            st.store.entries.compactMap { dir, meta in
                guard let ns = meta.namespace(namespace), !ns.isEmpty else { return nil }
                return (directory: dir, data: ns)
            }
        }
    }

    /// Save what changed here since the last save. After an error the changes are still unsaved, so the next
    /// save includes them.
    public func save(tryingFor seconds: TimeInterval = 3) throws {
        let snapshot = state.withLock { $0.store }
        try snapshot.save(to: projectRoot, tryingFor: seconds)
        state.withLock { $0.store.markSaved(snapshot.entries) }
    }

    /// Get the underlying store (for consumers that need direct access).
    public var metadataStore: DirectoryMetadataStore {
        get { state.withLock { $0.store } }
        set { state.withLock { $0.store = newValue } }
    }

    // MARK: - Hashing

    /// Compute a hash of the file list in a directory (Tier 1 trigger).
    /// Changes when files are added, removed, or renamed. Very cheap.
    public static func computeStructureHash(directory: String) -> String {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: directory) else {
            return ""
        }

        // Sort for determinism, include file sizes
        var entries: [String] = []
        for item in items.sorted() {
            let path = (directory as NSString).appendingPathComponent(item)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                entries.append(item)
            }
        }

        let joined = entries.joined(separator: "\n")
        return sha256Hex(Data(joined.utf8))
    }

    /// Compute a hash of file contents in a directory (Tier 2 trigger).
    /// More expensive — reads file contents. Only computed when structure changes.
    public static func computeContentHash(directory: String) -> String {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: directory) else {
            return ""
        }

        var hasher = SHA256()
        for item in items.sorted() {
            let path = (directory as NSString).appendingPathComponent(item)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                if let data = fm.contents(atPath: path) {
                    hasher.update(data: Data(item.utf8))
                    hasher.update(data: Data([0]))
                    hasher.update(data: data)
                    hasher.update(data: Data([0]))
                }
            }
        }
        return sha256Hex(hasher.finalize())
    }

    private static func sha256Hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.hexEncodedString()
    }

    private static func isExistingDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    // MARK: - Helpers

    private func relativize(_ path: String) -> String {
        if path.hasPrefix(projectRoot) {
            let rel = String(path.dropFirst(projectRoot.count))
            if rel.hasPrefix("/") { return String(rel.dropFirst()) }
            return rel.isEmpty ? "." : rel
        }
        return path
    }
}
