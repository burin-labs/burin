//
//  IncrementalContextMaintenanceCoordinator.swift
//  BurinCore
//
//  Incremental maintenance for project context:
//  - refresh: deterministic scan + metadata refresh, safe during active runs
//  - librarian: deferred fuzzy enrichment + skill/template regeneration
//  - churn grounded enrichment: default-off, deferred fact-block refresh for
//    high-churn directories
//

import Foundation

private let maintenanceLog = BurinLogger(subsystem: "com.burin.code", category: "ContextMaintenance")

public final class IncrementalContextMaintenanceCoordinator: @unchecked Sendable {

    public enum ScanRefreshMode: String {
        case incremental
        case full
    }

    public enum Lane: String, Sendable {
        case refresh
        case librarian
        case churnGroundedEnrichment = "churn_grounded_enrichment"
        case fileBlurb = "file_blurb"

        var pipelineName: String {
            switch self {
            case .refresh:
                return "infra/refresh-context"
            case .librarian:
                return "infra/librarian-refresh"
            case .churnGroundedEnrichment:
                return "infra/churn-grounded-refresh"
            case .fileBlurb:
                return "infra/model-path-blurbs"
            }
        }

        var timeout: TimeInterval {
            switch self {
            case .refresh:
                return 30
            case .librarian:
                return 90
            case .churnGroundedEnrichment:
                return 120
            case .fileBlurb:
                return 120
            }
        }
    }

    public static let churnGroundedEnrichmentFeatureFlag = "context.churn_grounded_enrichment"
    public static let churnGroundedEnrichmentEnvVar = "BURIN_CHURN_GROUNDED_ENRICHMENT"

    public typealias PipelineExecutor = @Sendable (
        _ pipeline: String,
        _ input: HarnValue,
        _ scanResult: ScanResult,
        _ timeout: TimeInterval
    ) async -> String?

    /// Hook the coordinator fires whenever it observes file-system changes.
    /// The daemon uses it to notify LSP servers about modified buffers; the
    /// hostlib code index is owned per-VM (#403) so it doesn't need a Swift-
    /// side refresh — agents reindex lazily on next use.
    public typealias CodeIndexRefresher = @Sendable (_ changedAbsolutePaths: [String], _ removedAbsolutePaths: [String]) async -> Void

    /// Produces a fresh `ScanResult`. The default implementation runs the
    /// Harn hostlib scanner; tests inject a fast deterministic alternative so
    /// they don't pay the binary spawn cost on every refresh.
    public typealias ScanRefresher = @Sendable () async -> ScanResult?

    private let projectRoot: String
    private let resolvedProjectRoot: String
    private let extraEnvironment: [String: String]
    let debounceQueue = DispatchQueue(label: "com.burin.code.context-maintenance")
    private var refreshTimer: (any MaintenanceCancellable)?
    private var librarianTimer: (any MaintenanceCancellable)?
    private var churnGroundedEnrichmentTimer: (any MaintenanceCancellable)?
    private var pendingRefreshPaths: Set<String> = []
    private var pendingLibrarianPaths: Set<String> = []
    private var pendingChurnGroundedEnrichmentPaths: Set<String> = []
    private var oldestPendingRefreshAt: Date?
    private var oldestPendingLibrarianAt: Date?
    private var oldestPendingChurnGroundedEnrichmentAt: Date?
    private var isRefreshRunning = false
    private var needsAnotherRefreshPass = false
    private var isLibrarianRunning = false
    private var needsAnotherLibrarianPass = false
    private var isChurnGroundedEnrichmentRunning = false
    private var needsAnotherChurnGroundedEnrichmentPass = false

    private let scanResultProvider: @Sendable () -> ScanResult?
    private let scanResultUpdater: @Sendable (ScanResult) -> Void
    private let logSink: @Sendable (String) -> Void
    private let pipelineExecutor: PipelineExecutor?
    private let codeIndexRefresher: CodeIndexRefresher?
    private let scanRefresher: ScanRefresher
    private let churnGroundedEnrichmentEnabled: Bool
    private let clock: MaintenanceClock
    /// Persistent projection of in-memory lane queues. Survives process
    /// restarts so the user sees pending work after a crash, and so failed
    /// pipeline runs can be retried explicitly via `/context retry`.
    public let queueStore: MaintenanceQueueStore

    /// Quiet-period required before a refresh fires when events keep arriving.
    public var debounceInterval: TimeInterval = 0.75
    /// Maximum wall time the oldest pending path may sit in the queue before
    /// refresh fires regardless of ongoing enqueues. Prevents continuous
    /// edits from stalling refresh indefinitely.
    public var refreshMaxDelay: TimeInterval = 2.0
    public var librarianDebounceInterval: TimeInterval = 4.0
    public var librarianMaxDelay: TimeInterval = 8.0
    public var churnGroundedEnrichmentDebounceInterval: TimeInterval = 4.0
    public var churnGroundedEnrichmentMaxDelay: TimeInterval = 8.0

    public init(
        projectRoot: String,
        extraEnvironment: [String: String] = [:],
        scanResultProvider: @escaping @Sendable () -> ScanResult? = { nil },
        scanResultUpdater: @escaping @Sendable (ScanResult) -> Void = { _ in },
        log: (@Sendable (String) -> Void)? = nil,
        pipelineExecutor: PipelineExecutor? = nil,
        codeIndexRefresher: CodeIndexRefresher? = nil,
        scanRefresher: ScanRefresher? = nil,
        churnGroundedEnrichmentEnabled: Bool = false,
        clock: MaintenanceClock? = nil,
        queueStore: MaintenanceQueueStore? = nil,
        debounceInterval: TimeInterval = 0.75,
        refreshMaxDelay: TimeInterval = 2.0,
        librarianDebounceInterval: TimeInterval = 4.0,
        librarianMaxDelay: TimeInterval = 8.0,
        churnGroundedEnrichmentDebounceInterval: TimeInterval = 4.0,
        churnGroundedEnrichmentMaxDelay: TimeInterval = 8.0
    ) {
        self.projectRoot = projectRoot
        self.resolvedProjectRoot = Self.realPath(projectRoot)
        self.extraEnvironment = extraEnvironment
        self.scanResultProvider = scanResultProvider
        self.scanResultUpdater = scanResultUpdater
        self.logSink = log ?? { message in maintenanceLog.info("\(message)") }
        self.pipelineExecutor = pipelineExecutor
        self.codeIndexRefresher = codeIndexRefresher
        let resolvedRoot = projectRoot
        self.scanRefresher = scanRefresher ?? { await HarnHostlibScanner(projectRoot: resolvedRoot).scan() }
        self.churnGroundedEnrichmentEnabled = churnGroundedEnrichmentEnabled
        self.clock = clock ?? MaintenanceClock.wallClock(queue: debounceQueue)
        self.queueStore = queueStore ?? MaintenanceQueueStore(projectRoot: projectRoot)
        self.debounceInterval = debounceInterval
        self.refreshMaxDelay = refreshMaxDelay
        self.librarianDebounceInterval = librarianDebounceInterval
        self.librarianMaxDelay = librarianMaxDelay
        self.churnGroundedEnrichmentDebounceInterval = churnGroundedEnrichmentDebounceInterval
        self.churnGroundedEnrichmentMaxDelay = churnGroundedEnrichmentMaxDelay

        // Resume any paths that were persisted by a previous process. We restore
        // them into the matching in-memory pending sets. This is the "pending
        // maintenance survives process restart" leg of issue #803.
        resumePersistedQueue()
    }

    public static func resolvedChurnGroundedEnrichmentEnabled(
        featureFlags: FeatureFlags = .shared,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let configured = BurinEnvironmentFlag.parse(environment[churnGroundedEnrichmentEnvVar]) {
            return configured
        }
        return featureFlags.variant(churnGroundedEnrichmentFeatureFlag, fallback: "off").isOn
    }

    private func resumePersistedQueue() {
        let snapshot = queueStore.snapshot()
        guard !snapshot.pending.isEmpty else { return }
        let refreshPaths = Set(snapshot.pending.filter { $0.lane == .refresh }.map(\.path))
        let librarianPaths = Set(snapshot.pending.filter { $0.lane == .librarian }.map(\.path))
        let churnGroundedPaths = churnGroundedEnrichmentEnabled
            ? Set(snapshot.pending.filter { $0.lane == .churnGroundedEnrichment }.map(\.path))
            : Set<String>()
        let now = clock.now()
        debounceQueue.async { [weak self] in
            guard let self else { return }
            if !refreshPaths.isEmpty {
                self.pendingRefreshPaths.formUnion(refreshPaths)
                self.oldestPendingRefreshAt = now
            }
            if !librarianPaths.isEmpty {
                self.pendingLibrarianPaths.formUnion(librarianPaths)
                self.oldestPendingLibrarianAt = now
            }
            if !churnGroundedPaths.isEmpty {
                self.pendingChurnGroundedEnrichmentPaths.formUnion(churnGroundedPaths)
                self.oldestPendingChurnGroundedEnrichmentAt = now
            }
            self.log(
                "restored pending from disk refresh=\(refreshPaths.count) "
                    + "librarian=\(librarianPaths.count) "
                    + "churn_grounded=\(churnGroundedPaths.count)"
            )
            if !self.pendingRefreshPaths.isEmpty {
                self.resetRefreshTimer()
            }
            if !self.pendingLibrarianPaths.isEmpty {
                self.scheduleLibrarianIfEligible(reason: "resume")
            }
            if !self.pendingChurnGroundedEnrichmentPaths.isEmpty {
                self.scheduleChurnGroundedEnrichmentIfEligible(reason: "resume")
            }
        }
    }

    public func enqueue(paths: [String], origin: String) {
        let normalized = normalizedRelevantPaths(paths)
        guard !normalized.isEmpty else { return }

        // Persist before scheduling so a crash between enqueue and flush
        // still leaves the next process the work to do.
        queueStore.enqueue(paths: normalized, lane: .refresh, now: clock.now())
        queueStore.enqueue(paths: normalized, lane: .librarian, now: clock.now())
        if churnGroundedEnrichmentEnabled {
            queueStore.enqueue(paths: normalized, lane: .churnGroundedEnrichment, now: clock.now())
        }

        debounceQueue.async { [weak self] in
            guard let self else { return }
            let now = self.clock.now()
            if self.pendingRefreshPaths.isEmpty {
                self.oldestPendingRefreshAt = now
            }
            if self.pendingLibrarianPaths.isEmpty {
                self.oldestPendingLibrarianAt = now
            }
            if self.churnGroundedEnrichmentEnabled && self.pendingChurnGroundedEnrichmentPaths.isEmpty {
                self.oldestPendingChurnGroundedEnrichmentAt = now
            }
            self.pendingRefreshPaths.formUnion(normalized)
            self.pendingLibrarianPaths.formUnion(normalized)
            if self.churnGroundedEnrichmentEnabled {
                self.pendingChurnGroundedEnrichmentPaths.formUnion(normalized)
            }
            self.log("queued origin=\(origin) paths=\(normalized.count)")

            if let oldest = self.oldestPendingRefreshAt,
               now.timeIntervalSince(oldest) >= self.refreshMaxDelay {
                self.log("refresh max-delay reached, firing now")
                self.flushPendingRefresh()
            } else {
                self.resetRefreshTimer()
            }
        }
    }

    public func agentRunDidStart() {
        debounceQueue.async { [weak self] in
            self?.cancelDeferredTimers()
            self?.log("foreground run started")
        }
    }

    public func agentRunDidFinish() {
        debounceQueue.async { [weak self] in
            guard let self else { return }
            self.log("foreground run finished")
            self.scheduleLibrarianIfEligible(reason: "agent_finish", delay: 0.25)
            self.scheduleChurnGroundedEnrichmentIfEligible(reason: "agent_finish", delay: 0.25)
        }
    }

    public func runNow(paths: [String], lane: Lane, origin: String = "manual") async -> String? {
        let normalized = normalizedRelevantPaths(paths)
        guard !normalized.isEmpty else { return nil }
        log("direct lane=\(lane.rawValue) origin=\(origin) paths=\(normalized.count)")
        switch lane {
        case .refresh:
            return await performRefresh(changedPaths: normalized)
        case .librarian:
            return await performLibrarian(changedPaths: normalized)
        case .churnGroundedEnrichment:
            return await performChurnGroundedEnrichment(changedPaths: normalized)
        case .fileBlurb:
            return await Self.runFileBlurbLane(projectRoot: projectRoot, visiblePaths: normalized)
        }
    }

    /// Demand-driven maintenance lane for the file tree. Its caller already
    /// debounces FSEvents and supplies visible paths, so no second timer or
    /// whole-repository scanner is installed by this lane.
    public static func runFileBlurbLane(
        projectRoot: String,
        visiblePaths: [String],
        background: Bool = false
    ) async -> String? {
        await FileBlurbGenerationService.run(
            projectRoot: projectRoot,
            visiblePaths: visiblePaths,
            background: background
        )
    }

    /// Move every retry-eligible failed entry back onto the pending queue and
    /// trigger an immediate flush. Returns the result of the underlying queue
    /// retry so callers can report `moved=N permanently_failed=M`. Used by
    /// `/context retry` and headless context maintenance flows.
    @discardableResult
    public func retryFailedMaintenance() -> MaintenanceQueueStore.RetryResult {
        let now = clock.now()
        var retryableLanes: Set<MaintenanceQueueEntry.Lane> = [.refresh, .librarian]
        if churnGroundedEnrichmentEnabled {
            retryableLanes.insert(.churnGroundedEnrichment)
        }
        let result = queueStore.retryFailed(now: now, lanes: retryableLanes)
        let movedRefresh = Set(result.movedToPending.filter { $0.lane == .refresh }.map(\.path))
        let movedLibrarian = Set(result.movedToPending.filter { $0.lane == .librarian }.map(\.path))
        let movedChurnGrounded = churnGroundedEnrichmentEnabled
            ? Set(result.movedToPending.filter { $0.lane == .churnGroundedEnrichment }.map(\.path))
            : Set<String>()
        debounceQueue.async { [weak self] in
            guard let self else { return }
            if !movedRefresh.isEmpty {
                if self.pendingRefreshPaths.isEmpty {
                    self.oldestPendingRefreshAt = now
                }
                self.pendingRefreshPaths.formUnion(movedRefresh)
            }
            if !movedLibrarian.isEmpty {
                if self.pendingLibrarianPaths.isEmpty {
                    self.oldestPendingLibrarianAt = now
                }
                self.pendingLibrarianPaths.formUnion(movedLibrarian)
            }
            if !movedChurnGrounded.isEmpty {
                if self.pendingChurnGroundedEnrichmentPaths.isEmpty {
                    self.oldestPendingChurnGroundedEnrichmentAt = now
                }
                self.pendingChurnGroundedEnrichmentPaths.formUnion(movedChurnGrounded)
            }
            self.log(
                "retry moved refresh=\(movedRefresh.count) "
                    + "librarian=\(movedLibrarian.count) "
                    + "churn_grounded=\(movedChurnGrounded.count) "
                    + "permanent=\(result.permanentlyFailed.count)"
            )
            if !self.pendingRefreshPaths.isEmpty {
                self.flushPendingRefresh()
            }
            if !self.pendingLibrarianPaths.isEmpty {
                self.scheduleLibrarianIfEligible(reason: "retry")
            }
            if !self.pendingChurnGroundedEnrichmentPaths.isEmpty {
                self.scheduleChurnGroundedEnrichmentIfEligible(reason: "retry")
            }
        }
        return result
    }

    /// Snapshot of the persisted queue. Read-only convenience for surface
    /// renderers; callers must not mutate the returned struct.
    public func queueSnapshot() -> MaintenanceQueueState {
        queueStore.snapshot()
    }
}

extension IncrementalContextMaintenanceCoordinator {
    private func normalizedRelevantPaths(_ paths: [String]) -> [String] {
        paths.compactMap {
            Self.normalize(path: $0, projectRoot: projectRoot, resolvedProjectRoot: resolvedProjectRoot)
        }.filter { Self.isRelevant(relativePath: $0) }
    }

    private func resetRefreshTimer() {
        refreshTimer?.cancel()
        refreshTimer = clock.schedule(debounceInterval) { [weak self] in
            self?.flushPendingRefresh()
        }
    }

    private func resetLibrarianTimer(delay: TimeInterval? = nil) {
        librarianTimer?.cancel()
        librarianTimer = clock.schedule(delay ?? librarianDebounceInterval) { [weak self] in
            self?.flushPendingLibrarian()
        }
    }

    private func cancelLibrarianTimer() {
        librarianTimer?.cancel()
        librarianTimer = nil
    }

    private func resetChurnGroundedEnrichmentTimer(delay: TimeInterval? = nil) {
        churnGroundedEnrichmentTimer?.cancel()
        churnGroundedEnrichmentTimer = clock.schedule(delay ?? churnGroundedEnrichmentDebounceInterval) { [weak self] in
            self?.flushPendingChurnGroundedEnrichment()
        }
    }

    private func cancelChurnGroundedEnrichmentTimer() {
        churnGroundedEnrichmentTimer?.cancel()
        churnGroundedEnrichmentTimer = nil
    }

    private func cancelDeferredTimers() {
        cancelLibrarianTimer()
        cancelChurnGroundedEnrichmentTimer()
    }

    private func scheduleLibrarianIfEligible(reason: String, delay: TimeInterval? = nil) {
        guard !pendingLibrarianPaths.isEmpty else { return }
        guard !hasForegroundAgentActivity() else {
            log("librarian deferred reason=\(reason) pending_paths=\(pendingLibrarianPaths.count)")
            return
        }
        if let oldest = oldestPendingLibrarianAt,
           clock.now().timeIntervalSince(oldest) >= librarianMaxDelay {
            log("librarian max-delay reached, firing now reason=\(reason)")
            flushPendingLibrarian()
            return
        }
        resetLibrarianTimer(delay: delay)
    }

    private func scheduleChurnGroundedEnrichmentIfEligible(reason: String, delay: TimeInterval? = nil) {
        guard churnGroundedEnrichmentEnabled else { return }
        guard !pendingChurnGroundedEnrichmentPaths.isEmpty else { return }
        guard !isLibrarianRunning && pendingLibrarianPaths.isEmpty else {
            log("churn-grounded enrichment deferred reason=\(reason) waiting_for_librarian")
            return
        }
        guard !hasForegroundAgentActivity() else {
            log(
                "churn-grounded enrichment deferred reason=\(reason) "
                    + "pending_paths=\(pendingChurnGroundedEnrichmentPaths.count)"
            )
            return
        }
        if let oldest = oldestPendingChurnGroundedEnrichmentAt,
           clock.now().timeIntervalSince(oldest) >= churnGroundedEnrichmentMaxDelay {
            log("churn-grounded enrichment max-delay reached, firing now reason=\(reason)")
            flushPendingChurnGroundedEnrichment()
            return
        }
        resetChurnGroundedEnrichmentTimer(delay: delay)
    }

    private func flushPendingRefresh() {
        guard !pendingRefreshPaths.isEmpty else { return }
        if isRefreshRunning {
            needsAnotherRefreshPass = true
            return
        }

        refreshTimer?.cancel()
        refreshTimer = nil
        let changedPaths = Array(pendingRefreshPaths).sorted()
        pendingRefreshPaths.removeAll()
        oldestPendingRefreshAt = nil
        isRefreshRunning = true

        let drainedEntries = queueStore.beginRun(lane: .refresh, now: clock.now())

        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let summary = await self.performRefresh(changedPaths: changedPaths)
            if summary == nil {
                self.queueStore.recordFailures(
                    drainedEntries,
                    reason: "refresh pipeline returned no result",
                    now: self.clock.now()
                )
            }
            self.queueStore.endRun(lane: .refresh, now: self.clock.now())
            self.debounceQueue.async {
                self.isRefreshRunning = false
                if self.needsAnotherRefreshPass || !self.pendingRefreshPaths.isEmpty {
                    self.needsAnotherRefreshPass = false
                    self.flushPendingRefresh()
                }
                self.scheduleLibrarianIfEligible(reason: "refresh_complete")
                self.scheduleChurnGroundedEnrichmentIfEligible(reason: "refresh_complete")
            }
        }
    }

    private func flushPendingLibrarian() {
        guard !pendingLibrarianPaths.isEmpty else { return }
        guard !hasForegroundAgentActivity() else {
            scheduleLibrarianIfEligible(reason: "foreground_guard")
            return
        }
        if isLibrarianRunning {
            needsAnotherLibrarianPass = true
            return
        }

        librarianTimer?.cancel()
        librarianTimer = nil
        let changedPaths = Array(pendingLibrarianPaths).sorted()
        pendingLibrarianPaths.removeAll()
        oldestPendingLibrarianAt = nil
        isLibrarianRunning = true

        let drainedEntries = queueStore.beginRun(lane: .librarian, now: clock.now())

        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let summary = await self.performLibrarian(changedPaths: changedPaths)
            if summary == nil {
                self.queueStore.recordFailures(
                    drainedEntries,
                    reason: "librarian pipeline returned no result",
                    now: self.clock.now()
                )
            }
            self.queueStore.endRun(lane: .librarian, now: self.clock.now())
            self.debounceQueue.async {
                self.isLibrarianRunning = false
                if self.needsAnotherLibrarianPass || !self.pendingLibrarianPaths.isEmpty {
                    self.needsAnotherLibrarianPass = false
                    self.scheduleLibrarianIfEligible(reason: "librarian_complete")
                } else {
                    self.scheduleChurnGroundedEnrichmentIfEligible(reason: "librarian_complete")
                }
            }
        }
    }

    private func flushPendingChurnGroundedEnrichment() {
        guard churnGroundedEnrichmentEnabled else { return }
        guard !pendingChurnGroundedEnrichmentPaths.isEmpty else { return }
        guard !hasForegroundAgentActivity() else {
            scheduleChurnGroundedEnrichmentIfEligible(reason: "foreground_guard")
            return
        }
        if isChurnGroundedEnrichmentRunning {
            needsAnotherChurnGroundedEnrichmentPass = true
            return
        }

        churnGroundedEnrichmentTimer?.cancel()
        churnGroundedEnrichmentTimer = nil
        let changedPaths = Array(pendingChurnGroundedEnrichmentPaths).sorted()
        pendingChurnGroundedEnrichmentPaths.removeAll()
        oldestPendingChurnGroundedEnrichmentAt = nil
        isChurnGroundedEnrichmentRunning = true

        let drainedEntries = queueStore.beginRun(lane: .churnGroundedEnrichment, now: clock.now())

        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let summary = await self.performChurnGroundedEnrichment(changedPaths: changedPaths)
            if summary == nil {
                self.queueStore.recordFailures(
                    drainedEntries,
                    reason: "churn-grounded enrichment pipeline returned no result",
                    now: self.clock.now()
                )
            }
            self.queueStore.endRun(lane: .churnGroundedEnrichment, now: self.clock.now())
            self.debounceQueue.async {
                self.isChurnGroundedEnrichmentRunning = false
                if self.needsAnotherChurnGroundedEnrichmentPass
                    || !self.pendingChurnGroundedEnrichmentPaths.isEmpty {
                    self.needsAnotherChurnGroundedEnrichmentPass = false
                    self.scheduleChurnGroundedEnrichmentIfEligible(reason: "churn_grounded_complete")
                }
            }
        }
    }

    private func hasForegroundAgentActivity() -> Bool {
        ProjectForegroundActivity.hasActiveRuns(projectRoot: projectRoot)
    }

    private func performRefresh(changedPaths: [String]) async -> String? {
        let start = Date()
        let providedScan = scanResultProvider()
        let initialScan = (providedScan?.scanCoverage == .unavailable ? nil : providedScan)
            ?? ScanResultCache.loadLastKnown(projectRoot: projectRoot)
        let refreshMode = Self.determineRefreshMode(
            changedPaths: changedPaths,
            currentScanResult: initialScan,
            projectRoot: projectRoot
        )
        log("refresh start paths=\(changedPaths.count) scan_mode=\(refreshMode.rawValue)")

        let scanResult = await refreshedScanResult(initialScan: initialScan)
        scanResultUpdater(scanResult)
        if scanResult.scanCoverage == .complete {
            persistDeterministicMetadata(scanResult)
        } else {
            log("scan incomplete; retaining existing deterministic metadata")
        }

        if let refresher = codeIndexRefresher {
            var presentAbsolute: [String] = []
            var removedAbsolute: [String] = []
            for relativePath in changedPaths {
                let absolute = (projectRoot as NSString).appendingPathComponent(relativePath)
                if FileManager.default.fileExists(atPath: absolute) {
                    presentAbsolute.append(absolute)
                } else {
                    removedAbsolute.append(absolute)
                }
            }
            if !presentAbsolute.isEmpty || !removedAbsolute.isEmpty {
                await refresher(presentAbsolute, removedAbsolute)
            }
        }

        // Propagate pipeline failure (nil) up to the caller verbatim so the
        // queue store can move drained entries into the failed list. The
        // previous "?? no summary" mask hid pipeline failure entirely.
        let summary = await executeLane(
            .refresh,
            changedPaths: changedPaths,
            scanMode: refreshMode.rawValue,
            scanResult: scanResult
        )
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        log(
            "refresh complete paths=\(changedPaths.count) scan_mode=\(refreshMode.rawValue) "
                + "duration_ms=\(durationMs) summary=\(summary ?? "no summary")"
        )
        return summary
    }

    private func performLibrarian(changedPaths: [String]) async -> String? {
        let start = Date()
        let scanResult = await currentOrFreshScanResult()
        let summary = await executeLane(
            .librarian,
            changedPaths: changedPaths,
            scanMode: "deferred",
            scanResult: scanResult
        )
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        log(
            "librarian complete paths=\(changedPaths.count) "
                + "duration_ms=\(durationMs) summary=\(summary ?? "no summary")"
        )
        return summary
    }

    private func performChurnGroundedEnrichment(changedPaths: [String]) async -> String? {
        let start = Date()
        let scanResult = await currentOrFreshScanResult()
        let summary = await executeLane(
            .churnGroundedEnrichment,
            changedPaths: changedPaths,
            scanMode: "deferred",
            scanResult: scanResult
        )
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        log(
            "churn-grounded enrichment complete paths=\(changedPaths.count) "
                + "duration_ms=\(durationMs) summary=\(summary ?? "no summary")"
        )
        return summary
    }

    private func refreshedScanResult(initialScan: ScanResult?) async -> ScanResult {
        if let scanned = await scanRefresher() {
            return scanned
        }
        if var initialScan, initialScan.scanCoverage != .unavailable {
            log("scan refresher returned nil; retaining initial scan as stale")
            initialScan.scanCoverage = .stale
            if !ScanResultCache.markStale(projectRoot: projectRoot) {
                log("scan refresher returned nil; stale scan coverage not persisted")
            }
            return initialScan
        }
        log("scan refresher returned nil and no initial scan; returning empty scan")
        return ScanResult.empty(projectRoot: projectRoot)
    }

    private func currentOrFreshScanResult() async -> ScanResult {
        if let current = scanResultProvider(), current.scanCoverage != .unavailable {
            return current
        }
        if let cached = ScanResultCache.loadLastKnown(projectRoot: projectRoot) {
            scanResultUpdater(cached)
            return cached
        }
        if let scanned = await scanRefresher() {
            scanResultUpdater(scanned)
            return scanned
        }
        log("scan refresher returned nil; returning empty scan")
        let empty = ScanResult.empty(projectRoot: projectRoot)
        scanResultUpdater(empty)
        return empty
    }

    private func persistDeterministicMetadata(_ scanResult: ScanResult) {
        MetadataStorage.shared.invalidateCache(for: projectRoot)
        let existingStore = DirectoryMetadataStore.load(from: projectRoot)
        let rebuiltStore = DirectoryMetadataStore.build(from: scanResult, mergeInto: existingStore)
        try? rebuiltStore.save(to: projectRoot)
        MetadataStorage.shared.invalidateCache(for: projectRoot)
    }

    private func executeLane(
        _ lane: Lane,
        changedPaths: [String],
        scanMode: String,
        scanResult: ScanResult
    ) async -> String? {
        let changedDirs = Array(Set(changedPaths.map(Self.directory(of:)))).sorted()
        let input: HarnValue = .dict([
            "changed_paths": .list(changedPaths.map { .string($0) }),
            "changed_dirs": .list(changedDirs.map { .string($0) }),
            "scan_mode": .string(scanMode)
        ])

        if let pipelineExecutor {
            return await pipelineExecutor(lane.pipelineName, input, scanResult, lane.timeout)
        }

        let runner = LightweightPipelineRunner(
            projectRoot: projectRoot,
            extraEnvironment: extraEnvironment,
            scanResult: scanResult,
            warningSink: { [weak self] message in
                self?.log("pipeline \(message)")
            }
        )
        return try? await runner.run(
            pipeline: lane.pipelineName,
            input: input,
            timeout: lane.timeout
        )
    }

    private func log(_ message: String) {
        logSink("[maintenance] \(message)")
    }

    /// POSIX realpath-backed symlink resolution. Foundation's
    /// `resolvingSymlinksInPath` deliberately leaves `/tmp`, `/var`, and other
    /// macOS firmlinks untouched, which makes path-prefix comparisons with
    /// FSEvents-delivered paths fail. realpath honors the firmlink.
    private static func realPath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else { return path }
        // `String(cString: [CChar])` is deprecated; decode the NUL-terminated
        // bytes (failable, per house style) and fall back to the input path if
        // the resolved path is not valid UTF-8.
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8) ?? path
    }

    static func determineRefreshMode(
        changedPaths: [String],
        currentScanResult: ScanResult?,
        projectRoot: String
    ) -> ScanRefreshMode {
        guard let currentScanResult else { return .full }
        let knownFiles = Set(currentScanResult.files.map(\.relativePath))
        let knownLanguages = Set(currentScanResult.files.map(\.language))

        for relativePath in changedPaths {
            let absolutePath = (projectRoot as NSString).appendingPathComponent(relativePath)
            let fileExists = FileManager.default.fileExists(atPath: absolutePath)
            if !fileExists { return .full }
            if Self.isManifestPath(relativePath) { return .full }
            if !knownFiles.contains(relativePath) { return .full }

            let ext = (relativePath as NSString).pathExtension.lowercased()
            if !ext.isEmpty && !knownLanguages.contains(ext) {
                return .full
            }
        }

        return .incremental
    }

    private static func normalize(path: String, projectRoot: String, resolvedProjectRoot: String) -> String? {
        let relative: String
        if path.hasPrefix(projectRoot + "/") {
            relative = String(path.dropFirst(projectRoot.count + 1))
        } else if path == projectRoot {
            relative = "."
        } else if path.hasPrefix(resolvedProjectRoot + "/") {
            relative = String(path.dropFirst(resolvedProjectRoot.count + 1))
        } else if path == resolvedProjectRoot {
            relative = "."
        } else if path.hasPrefix("/") {
            return nil
        } else {
            relative = path
        }

        let cleaned = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return cleaned.isEmpty ? "." : cleaned
    }

    private static func directory(of relativePath: String) -> String {
        let dir = (relativePath as NSString).deletingLastPathComponent
        return dir.isEmpty ? "." : dir
    }

    private static func isManifestPath(_ relativePath: String) -> Bool {
        let name = (relativePath as NSString).lastPathComponent
        return [
            "package.json", "pyproject.toml", "Cargo.toml", "go.mod",
            "Package.swift", "Gemfile", "pom.xml", "build.gradle", "build.gradle.kts"
        ].contains(name)
    }

    private static func isRelevant(relativePath: String) -> Bool {
        if relativePath == "." { return false }
        let ignoredComponents = Set([
            ".burin", ".harn", ".git", "node_modules", ".build", "build", "dist",
            "__pycache__", ".tox", ".venv", "venv", ".mypy_cache",
            "target", "Pods", "DerivedData", ".swiftpm", ".cache"
        ])
        let components = relativePath.components(separatedBy: "/")
        return !components.contains { ignoredComponents.contains($0) }
    }
}
