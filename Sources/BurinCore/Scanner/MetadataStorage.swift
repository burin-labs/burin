//
//  MetadataStorage.swift
//  BurinCore
//
//  Pluggable persistence layer for DirectoryMetadataStore: a backend
//  protocol plus a process-wide coordinator with an in-memory cache.
//

import Foundation

/// Protocol for pluggable metadata storage strategies.
public protocol MetadataStorageBackend {
    func save(_ store: DirectoryMetadataStore, to projectRoot: String) throws
    func load(from projectRoot: String) -> DirectoryMetadataStore?
    func loadShard(for directory: String, from projectRoot: String) -> DirectoryMetadataStore?
    func invalidate(directory: String, in projectRoot: String)
}

/// What a person, an agent or a pipeline is told when a save failed for good.
struct MetadataNotSaved: LocalizedError {
    let cause: Error

    var errorDescription: String? {
        ShardedMetadataStorage.isInUse(cause)
            ? "What Burin learned about this project wasn't saved because another program kept the files in use. Try again."
            : "What Burin learned about this project wasn't saved: \(cause.localizedDescription)"
    }
}

/// Central metadata storage coordinator with in-memory cache.
///
/// `shared` is a process-wide singleton reached concurrently from the scanner,
/// the daemon's file-watcher, and the background maintenance loop, so the
/// mutable `backend`/`cache` are kept behind a `MutexBox`. Backend I/O is held
/// under the lock too: these calls happen at file-system event rates, not in a
/// hot path, so full serialization is simpler than a read-outside-lock dance
/// and rules out both the data race and redundant duplicate loads.
///
/// `@unchecked Sendable` is sound for exactly that reason: the only mutable
/// state (`backend`, `cache`) lives inside `State`, reached exclusively through
/// `state.withLock`, and the stored `state`/`cacheTTL` properties are
/// immutable `let`s — so every concurrent access is serialized by the MutexBox.
public final class MetadataStorage: @unchecked Sendable {
    public static let shared = MetadataStorage()

    private struct Loaded {
        let store: DirectoryMetadataStore
        let rules: Data?
        let loadedAt = Date()
    }

    private struct State {
        var backend: MetadataStorageBackend = ShardedMetadataStorage()
        var cache: [String: Loaded] = [:]
    }

    private let state = MutexBox(initialState: State())
    private let cacheTTL: TimeInterval = 300

    private init() {}

    public func setBackend(_ backend: MetadataStorageBackend) {
        state.withLock { state in
            state.backend = backend
            state.cache.removeAll()
        }
    }

    private let openSaves = DispatchGroup()

    /// Tries again for up to `seconds` while another program uses the files. Between tries the lock is free, so
    /// readers don't wait for a save.
    public func save(
        _ store: DirectoryMetadataStore, to projectRoot: String, tryingFor seconds: TimeInterval = 3
    ) throws {
        let projectRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        let deadline = Date().addingTimeInterval(seconds)
        openSaves.enter() // For `waitForOpenSaves`.
        defer { openSaves.leave() }
        while true {
            do {
                try state.withLock { state in
                    try state.backend.save(store, to: projectRoot)
                    // The files can hold more than `store`, so the next reader takes them from disk.
                    state.cache.removeValue(forKey: projectRoot)
                }
                return
            } catch let error where ShardedMetadataStorage.isInUse(error) && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    /// For quitting: returns once no save is open, or after `seconds`.
    @discardableResult
    public func waitForOpenSaves(upTo seconds: TimeInterval) -> Bool {
        openSaves.wait(timeout: .now() + seconds) == .success
    }

    public func invalidateCache(for projectRoot: String) {
        let projectRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        state.withLock { $0.cache.removeValue(forKey: projectRoot) }
    }

    public func load(from projectRoot: String) -> DirectoryMetadataStore? {
        let projectRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        return state.withLock { state in
            let rules = ShardedMetadataStorage.savedTextRules(projectRoot: projectRoot)
            if let cached = state.cache[projectRoot],
               cached.rules == rules, Date().timeIntervalSince(cached.loadedAt) < cacheTTL {
                if ShardedMetadataStorage.metadataStorageExists(projectRoot: projectRoot) {
                    return cached.store
                }
                state.cache.removeValue(forKey: projectRoot)
            }
            guard let store = state.backend.load(from: projectRoot) else { return nil }
            state.cache[projectRoot] = Loaded(store: store, rules: rules)
            return store
        }
    }

    public func loadShard(for directory: String, from projectRoot: String) -> DirectoryMetadataStore? {
        state.withLock { $0.backend.loadShard(for: directory, from: WorkspaceTrustStore.normalizedProjectRoot(projectRoot)) }
    }

    public func invalidate(projectRoot: String) {
        invalidateCache(for: projectRoot)
    }

    public func invalidate(directory: String, in projectRoot: String) {
        let projectRoot = WorkspaceTrustStore.normalizedProjectRoot(projectRoot)
        state.withLock { state in
            state.cache.removeValue(forKey: projectRoot)
            state.backend.invalidate(directory: directory, in: projectRoot)
        }
    }
}
