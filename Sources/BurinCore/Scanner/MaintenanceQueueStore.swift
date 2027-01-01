//
//  MaintenanceQueueStore.swift
//  BurinCore
//
//  Disk-backed maintenance queue for incremental context-maintenance lanes.
//  Persists to `<projectRoot>/.burin/index/maintenance-queue.json` so
//  pending work survives a process restart, and so user-facing surfaces
//  (`/context`, the IDE inspector) can show pending and running work from the
//  same on-disk state the coordinator owns.
//
//  Layout intentionally mirrors the lane separation in
//  `IncrementalContextMaintenanceCoordinator`:
//    - `pending` entries are "edits that were observed but not yet flushed".
//      Each carries the lane that still needs to run plus the file path.
//      The coordinator removes entries from this
//      list when the lane drains.
//    - An entry whose run failed goes back to `pending` with its attempt
//      counted, and is given up after `maxAttempts`.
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
    public var lastRunAt: Date?
    public var runningLane: String?

    public init(
        pending: [MaintenanceQueueEntry] = [],
        lastRunAt: Date? = nil,
        runningLane: String? = nil
    ) {
        self.pending = pending
        self.lastRunAt = lastRunAt
        self.runningLane = runningLane
    }
}

/// File-backed maintenance queue. All public operations are thread-safe through
/// an internal lock; the coordinator owns one instance per project root.
public final class MaintenanceQueueStore: @unchecked Sendable {

    /// Failed runs after which an entry is given up.
    public static let maxAttempts = 3

    private let projectRoot: String
    private let lock = NSLock()
    private var state: MaintenanceQueueState

    public init(projectRoot: String) {
        self.projectRoot = projectRoot
        self.state = Self.load(projectRoot: projectRoot) ?? MaintenanceQueueState()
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
    /// failed ones go back to pending via `recordFailures`.
    public func endRun(lane _: MaintenanceQueueEntry.Lane, now: Date = Date()) {
        lock.lock()
        state.runningLane = nil
        state.lastRunAt = now
        lock.unlock()
        persist()
    }

    /// Put entries whose run failed back in `pending` with the attempt counted,
    /// so the next run takes them along. The third failure drops the entry.
    /// Returns the paths that are still due.
    public func recordFailures(
        _ entries: [MaintenanceQueueEntry],
        reason: String,
        now: Date = Date()
    ) -> [String] {
        guard !entries.isEmpty else { return [] }
        var due: [String] = []
        lock.lock()
        for var entry in entries {
            entry.attempts += 1
            entry.lastFailure = reason
            entry.lastFailedAt = now
            guard entry.attempts < Self.maxAttempts else {
                queueStoreLog.warning("gave up \(entry.lane.rawValue) for \(entry.path) after \(entry.attempts) attempts: \(reason)")
                continue
            }
            // The path may have been edited again while the run was going.
            state.pending.removeAll { $0.path == entry.path && $0.lane == entry.lane }
            state.pending.append(entry)
            due.append(entry.path)
        }
        lock.unlock()
        persist()
        return due
    }

    /// Drop everything. Intended for tests and workspace teardown.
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

    /// Returns nil if no on-disk state exists (caller starts from an empty queue).
    public static func load(projectRoot: String) -> MaintenanceQueueState? {
        let path = persistedPath(projectRoot: projectRoot)
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var loaded = try? decoder.decode(MaintenanceQueueState.self, from: data) else {
            queueStoreLog.warning("failed to decode maintenance queue at \(path); starting empty")
            return nil
        }
        // A previously-running lane that never recorded `endRun` (process
        // crash, kill -9) shouldn't leave the queue permanently "running".
        // The coordinator's in-memory state has been wiped, so clear the
        // flag on load.
        loaded.runningLane = nil
        return loaded
    }
}
