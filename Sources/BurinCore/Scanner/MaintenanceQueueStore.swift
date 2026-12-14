//
//  MaintenanceQueueStore.swift
//  BurinCore
//
//  Disk-backed maintenance queue for incremental context-maintenance lanes.
//  Persists to `<projectRoot>/.burin/index/maintenance-queue.json` so
//  pending work survives a process restart, and so user-facing surfaces
//  (`/context`, the IDE inspector) can show pending/running/failed counts and
//  drive retries from the same on-disk state the coordinator owns.
//
//  Layout intentionally mirrors the lane separation in
//  `IncrementalContextMaintenanceCoordinator`:
//    - `pending` entries are "edits that were observed but not yet flushed".
//      Each carries the lane that still needs to run plus the file path.
//      The coordinator removes entries from this
//      list when the lane drains.
//    - `failed` entries are paths that the pipeline raised on. They include
//      a retry counter (max 3 attempts) and the most recent failure reason.
//      `/context retry` re-enqueues retryable failed entries for active lanes;
//      anything older than `failedRetentionSeconds` is garbage-collected on
//      every load.
//
//  This file is intentionally additive — the in-memory queues inside the
//  coordinator remain authoritative for live execution. The on-disk state is
//  the durable, user-visible projection of those queues.
//

import Foundation

private let queueStoreLog = BurinLogger(subsystem: "com.burin.code", category: "MaintenanceQueueStore")

public struct MaintenanceQueueEntry: Codable, Equatable, Sendable, Hashable {
    public enum Lane: String, Codable, Sendable, CaseIterable {
        case refresh
        case librarian
        case churnGroundedEnrichment = "churn_grounded_enrichment"
    }

    public let path: String
    public let lane: Lane
    public let enqueuedAt: Date
    public var attempts: Int
    public var lastFailure: String?
    public var lastFailedAt: Date?

    public init(
        path: String,
        lane: Lane,
        enqueuedAt: Date,
        attempts: Int = 0,
        lastFailure: String? = nil,
        lastFailedAt: Date? = nil
    ) {
        self.path = path
        self.lane = lane
        self.enqueuedAt = enqueuedAt
        self.attempts = attempts
        self.lastFailure = lastFailure
        self.lastFailedAt = lastFailedAt
    }
}

public struct MaintenanceQueueState: Codable, Equatable, Sendable {
    public var pending: [MaintenanceQueueEntry]
    public var failed: [MaintenanceQueueEntry]
    public var lastRunAt: Date?
    public var runningLane: String?

    public init(
        pending: [MaintenanceQueueEntry] = [],
        failed: [MaintenanceQueueEntry] = [],
        lastRunAt: Date? = nil,
        runningLane: String? = nil
    ) {
        self.pending = pending
        self.failed = failed
        self.lastRunAt = lastRunAt
        self.runningLane = runningLane
    }
}

/// File-backed maintenance queue. All public operations are thread-safe through
/// an internal lock; the coordinator owns one instance per project root.
public final class MaintenanceQueueStore: @unchecked Sendable {

    /// Maximum number of retry attempts before a failed entry is marked
    /// permanently-failed and ignored by `/context retry`.
    public static let maxAttempts = 3

    /// Failed entries older than this are dropped on load. Matches the "1 hour"
    /// retention specified by issue #803.
    public static let failedRetentionSeconds: TimeInterval = 3600

    private let projectRoot: String
    private let lock = NSLock()
    private var state: MaintenanceQueueState

    public init(projectRoot: String, now: Date = Date()) {
        self.projectRoot = projectRoot
        self.state = Self.load(projectRoot: projectRoot, now: now) ?? MaintenanceQueueState()
    }

    // MARK: - Snapshot / counts

    /// Thread-safe copy of the current state for callers that need to render or
    /// inspect the queue without mutating it.
    public func snapshot() -> MaintenanceQueueState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    public var pendingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return state.pending.count
    }

    public var failedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return state.failed.count
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return state.runningLane != nil
    }

    // MARK: - Mutations

    /// Add `paths` to the pending list for `lane`. Idempotent on (path, lane).
    public func enqueue(paths: [String], lane: MaintenanceQueueEntry.Lane, now: Date = Date()) {
        guard !paths.isEmpty else { return }
        lock.lock()
        let existing = Set(state.pending.filter { $0.lane == lane }.map(\.path))
        for path in paths where !existing.contains(path) {
            state.pending.append(MaintenanceQueueEntry(path: path, lane: lane, enqueuedAt: now))
        }
        lock.unlock()
        persist()
    }

    /// Mark `lane` as running and clear pending entries for that lane (the
    /// coordinator has handed them to the pipeline). Returns the entries that
    /// were drained so the caller can re-mark them as failed if execution
    /// raises.
    @discardableResult
    public func beginRun(lane: MaintenanceQueueEntry.Lane, now: Date = Date()) -> [MaintenanceQueueEntry] {
        lock.lock()
        let drained = state.pending.filter { $0.lane == lane }
        state.pending.removeAll { $0.lane == lane }
        state.runningLane = lane.rawValue
        state.lastRunAt = now
        lock.unlock()
        persist()
        return drained
    }

    /// Mark the lane as no longer running. Call after the pipeline completes
    /// (whether or not it succeeded). Successful entries are simply gone;
    /// failures are surfaced via `recordFailures`.
    public func endRun(lane _: MaintenanceQueueEntry.Lane, now: Date = Date()) {
        lock.lock()
        state.runningLane = nil
        state.lastRunAt = now
        lock.unlock()
        persist()
    }

    /// Record that one or more entries failed during the most recent run.
    /// Each entry's `attempts` counter is incremented; entries with
    /// `attempts >= maxAttempts` remain in the failed list but are skipped by
    /// `retryFailed()`.
    public func recordFailures(
        _ entries: [MaintenanceQueueEntry],
        reason: String,
        now: Date = Date()
    ) {
        guard !entries.isEmpty else { return }
        lock.lock()
        for entry in entries {
            var updated = entry
            updated.attempts = entry.attempts + 1
            updated.lastFailure = reason
            updated.lastFailedAt = now
            // Replace any existing failed entry for the same (path, lane) so
            // the attempts counter compounds across runs.
            state.failed.removeAll { $0.path == entry.path && $0.lane == entry.lane }
            state.failed.append(updated)
        }
        lock.unlock()
        persist()
    }

    /// Re-enqueue failed entries whose attempts are still under the cap.
    /// When `lanes` is provided, failures for inactive lanes stay failed.
    /// Returns the list of (path, lane) tuples that were moved back to
    /// pending. Permanently-failed entries (attempts >= maxAttempts) stay in
    /// the failed list and the count is returned alongside.
    public struct RetryResult: Sendable, Equatable {
        public let movedToPending: [MaintenanceQueueEntry]
        public let permanentlyFailed: [MaintenanceQueueEntry]
    }

    @discardableResult
    public func retryFailed(
        now: Date = Date(),
        lanes: Set<MaintenanceQueueEntry.Lane>? = nil
    ) -> RetryResult {
        lock.lock()
        var moved: [MaintenanceQueueEntry] = []
        var permanent: [MaintenanceQueueEntry] = []
        var remaining: [MaintenanceQueueEntry] = []
        for entry in state.failed {
            if let lanes, !lanes.contains(entry.lane) {
                remaining.append(entry)
                continue
            }
            if entry.attempts >= Self.maxAttempts {
                permanent.append(entry)
                remaining.append(entry)
                continue
            }
            // Avoid duplicate pending entries for the same (path, lane).
            let alreadyPending = state.pending.contains { $0.path == entry.path && $0.lane == entry.lane }
            if !alreadyPending {
                state.pending.append(
                    MaintenanceQueueEntry(
                        path: entry.path,
                        lane: entry.lane,
                        enqueuedAt: now,
                        attempts: entry.attempts,
                        lastFailure: entry.lastFailure,
                        lastFailedAt: entry.lastFailedAt
                    )
                )
            }
            moved.append(entry)
        }
        state.failed = remaining
        lock.unlock()
        persist()
        return RetryResult(movedToPending: moved, permanentlyFailed: permanent)
    }

    /// Drop everything from both lists. Intended for tests and workspace
    /// teardown; user-facing flows should prefer `retryFailed()` or wait
    /// for natural GC.
    public func reset() {
        lock.lock()
        state = MaintenanceQueueState()
        lock.unlock()
        persist()
    }

    // MARK: - File-backed persistence

    public static func persistedPath(projectRoot: String) -> String {
        let indexDir = (projectRoot as NSString).appendingPathComponent(".burin/index")
        return (indexDir as NSString).appendingPathComponent("maintenance-queue.json")
    }

    private func persist() {
        let snapshot: MaintenanceQueueState = {
            lock.lock(); defer { lock.unlock() }
            return state
        }()
        let path = Self.persistedPath(projectRoot: projectRoot)
        let dir = (path as NSString).deletingLastPathComponent
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let data = try encoder.encode(snapshot)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            queueStoreLog.warning("failed to persist maintenance queue at \(path): \(error.localizedDescription)")
        }
    }

    /// Load + GC stale failures in one pass. Returns nil if no on-disk state
    /// exists (caller starts from an empty queue).
    public static func load(projectRoot: String, now: Date = Date()) -> MaintenanceQueueState? {
        let path = persistedPath(projectRoot: projectRoot)
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var loaded = try? decoder.decode(MaintenanceQueueState.self, from: data) else {
            queueStoreLog.warning("failed to decode maintenance queue at \(path); starting empty")
            return nil
        }
        // GC: drop failed entries older than the retention window. Pending
        // entries are kept regardless of age because they represent work the
        // coordinator still owes the project.
        let cutoff = now.addingTimeInterval(-failedRetentionSeconds)
        loaded.failed = loaded.failed.filter { entry in
            (entry.lastFailedAt ?? entry.enqueuedAt) >= cutoff
        }
        // A previously-running lane that never recorded `endRun` (process
        // crash, kill -9) shouldn't leave the queue permanently "running".
        // The coordinator's in-memory state has been wiped, so clear the
        // flag on load.
        loaded.runningLane = nil
        return loaded
    }
}
