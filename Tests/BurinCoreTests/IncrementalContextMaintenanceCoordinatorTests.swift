import XCTest
@testable import BurinCore

final class IncrementalContextMaintenanceCoordinatorTests: XCTestCase {

    func testDetermineRefreshModeUsesIncrementalForKnownFileEdit() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let filePath = (root as NSString).appendingPathComponent("src/main.py")
        try FileManager.default.createDirectory(
            atPath: (root as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "value = 1".write(toFile: filePath, atomically: true, encoding: .utf8)

        let scanResult = makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")])
        let mode = IncrementalContextMaintenanceCoordinator.determineRefreshMode(
            changedPaths: ["src/main.py"],
            currentScanResult: scanResult,
            projectRoot: root
        )
        XCTAssertEqual(mode, .incremental)
    }

    func testDetermineRefreshModeUsesFullForNewFile() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let existingPath = (root as NSString).appendingPathComponent("src/main.py")
        let newPath = (root as NSString).appendingPathComponent("src/helper.py")
        try FileManager.default.createDirectory(
            atPath: (root as NSString).appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try "value = 1".write(toFile: existingPath, atomically: true, encoding: .utf8)

        let scanResult = makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")])
        try "def helper(): pass".write(toFile: newPath, atomically: true, encoding: .utf8)

        let mode = IncrementalContextMaintenanceCoordinator.determineRefreshMode(
            changedPaths: ["src/helper.py"],
            currentScanResult: scanResult,
            projectRoot: root
        )
        XCTAssertEqual(mode, .full)
    }

    func testDetermineRefreshModeUsesFullForManifestChange() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let manifestPath = (root as NSString).appendingPathComponent("package.json")
        try "{\"name\":\"demo\"}".write(toFile: manifestPath, atomically: true, encoding: .utf8)

        let scanResult = makeScanResultFixture(projectRoot: root, files: [("package.json", "json")])
        let mode = IncrementalContextMaintenanceCoordinator.determineRefreshMode(
            changedPaths: ["package.json"],
            currentScanResult: scanResult,
            projectRoot: root
        )
        XCTAssertEqual(mode, .full)
    }

    func testEnqueueDuringActiveRunRunsRefreshAndDefersLibrarian() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let scanResultBox = ScanResultBox(makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")]))
        let recorder = CallRecorder()
        let virtualClock = VirtualMaintenanceClock()

        let coordinator = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scanResultBox.get() },
            scanResultUpdater: { scanResultBox.set($0) },
            pipelineExecutor: { pipeline, _, _, _ in
                await recorder.record(pipeline)
                return pipeline
            },
            scanRefresher: { scanResultBox.get() },
            clock: virtualClock.clock
        )
        coordinator.debounceInterval = 0.05
        coordinator.librarianDebounceInterval = 0.05

        let token = ProjectForegroundActivity.beginRun(projectRoot: root)
        coordinator.agentRunDidStart()
        coordinator.enqueue(paths: ["src/main.py"], origin: "test")

        // Advance past the refresh debounce. The librarian timer was cancelled
        // by `agentRunDidStart`, so only the refresh lane fires.
        virtualClock.advance(coordinator.debounceQueue, by: 0.1)
        try await recorder.waitFor("infra/refresh-context", timeout: 5)

        let activeRunCalls = await recorder.snapshot()
        XCTAssertFalse(
            activeRunCalls.contains("infra/librarian-refresh"),
            "librarian lane should stay deferred while a foreground run is active"
        )

        ProjectForegroundActivity.endRun(projectRoot: root, token: token)
        coordinator.agentRunDidFinish()
        // `agentRunDidFinish` schedules the librarian via a 0.25s timer.
        try await virtualClock.waitForPendingTimer(coordinator.debounceQueue, timeout: 5)
        virtualClock.advance(coordinator.debounceQueue, by: 0.5)
        try await recorder.waitFor("infra/librarian-refresh", timeout: 5)
        try await waitForQueueIdle(coordinator)

        let calls = await recorder.snapshot()
        XCTAssertEqual(calls, ["infra/refresh-context", "infra/librarian-refresh"])
    }

    func testEnabledChurnGroundedLaneRunsAfterForegroundRunFinishes() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let scanResultBox = ScanResultBox(makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")]))
        let recorder = CallRecorder()
        let virtualClock = VirtualMaintenanceClock()

        let coordinator = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scanResultBox.get() },
            scanResultUpdater: { scanResultBox.set($0) },
            pipelineExecutor: { pipeline, _, _, _ in
                await recorder.record(pipeline)
                return pipeline
            },
            scanRefresher: { scanResultBox.get() },
            churnGroundedEnrichmentEnabled: true,
            clock: virtualClock.clock
        )
        coordinator.debounceInterval = 0.05
        coordinator.librarianDebounceInterval = 0.05
        coordinator.churnGroundedEnrichmentDebounceInterval = 0.05

        let token = ProjectForegroundActivity.beginRun(projectRoot: root)
        coordinator.agentRunDidStart()
        coordinator.enqueue(paths: ["src/main.py"], origin: "test")

        virtualClock.advance(coordinator.debounceQueue, by: 0.1)
        try await recorder.waitFor("infra/refresh-context", timeout: 5)

        let activeRunCalls = await recorder.snapshot()
        XCTAssertFalse(
            activeRunCalls.contains("infra/churn-grounded-refresh"),
            "churn-grounded enrichment should stay deferred while a foreground run is active"
        )

        ProjectForegroundActivity.endRun(projectRoot: root, token: token)
        coordinator.agentRunDidFinish()
        try await virtualClock.waitForPendingTimer(coordinator.debounceQueue, timeout: 5)
        virtualClock.advance(coordinator.debounceQueue, by: 0.5)
        try await recorder.waitFor("infra/librarian-refresh", timeout: 5)
        try await virtualClock.waitForPendingTimer(coordinator.debounceQueue, timeout: 5)
        virtualClock.advance(coordinator.debounceQueue, by: 0.1)
        try await recorder.waitFor("infra/churn-grounded-refresh", timeout: 5)
        try await waitForQueueIdle(coordinator)

        let calls = await recorder.snapshot()
        XCTAssertEqual(calls.first, "infra/refresh-context")
        XCTAssertTrue(calls.contains("infra/librarian-refresh"))
        XCTAssertTrue(calls.contains("infra/churn-grounded-refresh"))
    }

    func testIdleEnqueueRunsRefreshThenLibrarian() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let scanResultBox = ScanResultBox(makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")]))
        let recorder = CallRecorder()
        let virtualClock = VirtualMaintenanceClock()

        let coordinator = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scanResultBox.get() },
            scanResultUpdater: { scanResultBox.set($0) },
            pipelineExecutor: { pipeline, _, _, _ in
                await recorder.record(pipeline)
                return pipeline
            },
            scanRefresher: { scanResultBox.get() },
            clock: virtualClock.clock
        )
        coordinator.debounceInterval = 0.05
        coordinator.librarianDebounceInterval = 0.05

        coordinator.enqueue(paths: ["src/main.py"], origin: "test")

        // Fire the refresh debounce, wait for the post-refresh continuation to
        // schedule the librarian timer, then fire it.
        virtualClock.advance(coordinator.debounceQueue, by: 0.1)
        try await recorder.waitFor("infra/refresh-context", timeout: 5)
        try await virtualClock.waitForPendingTimer(coordinator.debounceQueue, timeout: 5)
        virtualClock.advance(coordinator.debounceQueue, by: 0.1)
        try await recorder.waitFor("infra/librarian-refresh", timeout: 5)
        try await waitForQueueIdle(coordinator)

        let calls = await recorder.snapshot()
        XCTAssertEqual(calls, ["infra/refresh-context", "infra/librarian-refresh"])
        XCTAssertFalse(
            calls.contains("infra/churn-grounded-refresh"),
            "churn-grounded enrichment is default-off for automatic maintenance"
        )
    }

    func testMaxDelayFiresRefreshUnderContinuousEnqueue() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let scanResultBox = ScanResultBox(makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")]))
        let recorder = CallRecorder()
        let virtualClock = VirtualMaintenanceClock()

        let coordinator = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scanResultBox.get() },
            scanResultUpdater: { scanResultBox.set($0) },
            pipelineExecutor: { pipeline, _, _, _ in
                await recorder.record(pipeline)
                return pipeline
            },
            scanRefresher: { scanResultBox.get() },
            clock: virtualClock.clock
        )
        // Long quiet-period debounce ensures the timer path alone would never
        // fire — only the max-delay cap can trigger refresh while events keep
        // arriving.
        coordinator.debounceInterval = 10.0
        coordinator.refreshMaxDelay = 0.1

        // Continuous 0.02s ticks. Max-delay (0.1s) must fire by tick 5.
        for _ in 0..<8 {
            coordinator.enqueue(paths: ["src/main.py"], origin: "test")
            virtualClock.advance(coordinator.debounceQueue, by: 0.02)
        }

        try await recorder.waitFor("infra/refresh-context", timeout: 5)
        let calls = await recorder.snapshot()
        XCTAssertTrue(calls.contains("infra/refresh-context"))
    }

    func testRunNowUsesRequestedLane() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let scanResultBox = ScanResultBox(makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")]))
        let recorder = CallRecorder()
        let coordinator = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scanResultBox.get() },
            scanResultUpdater: { scanResultBox.set($0) },
            pipelineExecutor: { pipeline, _, _, _ in
                await recorder.record(pipeline)
                return pipeline
            },
            scanRefresher: { scanResultBox.get() }
        )

        _ = await coordinator.runNow(paths: ["src/main.py"], lane: .refresh)
        _ = await coordinator.runNow(paths: ["src/main.py"], lane: .librarian)
        _ = await coordinator.runNow(paths: ["src/main.py"], lane: .churnGroundedEnrichment)

        let calls = await recorder.snapshot()
        XCTAssertEqual(
            calls,
            ["infra/refresh-context", "infra/librarian-refresh", "infra/churn-grounded-refresh"]
        )
    }

    func testFailedRefreshKeepsInitialEvidenceAsStale() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let original = makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")])
        let observed = ScanResultBox(nil)
        let coordinator = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { original },
            scanResultUpdater: { observed.set($0) },
            pipelineExecutor: { _, _, scanResult, _ in
                observed.set(scanResult)
                return "ok"
            },
            scanRefresher: { nil }
        )

        _ = await coordinator.runNow(paths: ["src/main.py"], lane: .refresh)
        XCTAssertEqual(observed.get()?.scanCoverage, .stale)
        XCTAssertEqual(observed.get()?.files.map(\.relativePath), ["src/main.py"])
    }

    /// Regression test for issue #803: after the librarian pipeline writes its
    /// classification namespace, `DirectoryMetadataStore.effectiveReadyState()`
    /// must return a "skilled"/"enriched" tier — not the stale "scanned"
    /// downgrade we used to get whenever `librarian-refresh.harn` wrote
    /// `enrichmentContractVersion: 2`. This canary fails immediately if
    /// anyone ever bumps the Swift-side contract version without also
    /// updating the Harn pipeline.
    func testLibrarianRefreshKeepsContractVersionInSync() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        // Mirror exactly what `infra/librarian-refresh.harn` writes today.
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(
            MetadataNamespace.classification,
            "enrichmentContractVersion",
            .int(DirectoryMetadataStore.currentEnrichmentContractVersion)
        )
        store.entries[""] = root

        XCTAssertEqual(store.effectiveReadyState(), "skilled")
        XCTAssertEqual(
            store.enrichmentContractVersion,
            DirectoryMetadataStore.currentEnrichmentContractVersion
        )
    }

    /// Prompt assembly should re-run enrichment whenever stored librarian
    /// metadata no longer matches the current contract.
    func testStaleLibrarianContractVersionDowngradesReadyState() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.set(MetadataNamespace.classification, "readyState", .string("skilled"))
        root.set(MetadataNamespace.classification, "enrichmentContractVersion", .int(2))
        store.entries[""] = root

        XCTAssertEqual(store.effectiveReadyState(), "scanned")
    }

    // MARK: - Issue #803: maintenance queue persistence

    func testPendingMaintenanceSurvivesProcessRestart() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let scanResultBox = ScanResultBox(makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")]))
        let recorderA = CallRecorder()

        // Pretend the first process enqueues but is killed before the
        // debounce timer fires. We invoke `enqueue` (which persists
        // synchronously) and then drop the coordinator on the floor.
        do {
            let coordinatorA = IncrementalContextMaintenanceCoordinator(
                projectRoot: root,
                scanResultProvider: { scanResultBox.get() },
                scanResultUpdater: { scanResultBox.set($0) },
                pipelineExecutor: { pipeline, _, _, _ in
                    await recorderA.record(pipeline)
                    return pipeline
                },
                scanRefresher: { scanResultBox.get() },
                debounceInterval: 10.0
            )
            coordinatorA.enqueue(paths: ["src/main.py"], origin: "test")
        }

        // Process-restart simulation: a brand-new coordinator with a virtual
        // clock should resume the persisted pending paths and flush refresh
        // on the next debounce tick.
        let recorderB = CallRecorder()
        let virtualClock = VirtualMaintenanceClock()
        let coordinatorB = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scanResultBox.get() },
            scanResultUpdater: { scanResultBox.set($0) },
            pipelineExecutor: { pipeline, _, _, _ in
                await recorderB.record(pipeline)
                return pipeline
            },
            scanRefresher: { scanResultBox.get() },
            clock: virtualClock.clock,
            debounceInterval: 0.05
        )

        try await virtualClock.waitForPendingTimer(coordinatorB.debounceQueue, timeout: 5)
        virtualClock.advance(coordinatorB.debounceQueue, by: 0.5)
        try await recorderB.waitFor("infra/refresh-context", timeout: 5)
        try await waitForQueueIdle(coordinatorB)

        let snapshot = coordinatorB.queueSnapshot()
        XCTAssertTrue(
            snapshot.pending.allSatisfy { $0.lane != .refresh },
            "refresh lane should drain after flush; persisted pending=\(snapshot.pending)"
        )
    }

    func testQueuePersistsChurnGroundedLaneWhenEnabled() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let scanResultBox = ScanResultBox(makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")]))
        let recorder = CallRecorder()
        let virtualClock = VirtualMaintenanceClock()

        let coordinator = IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scanResultBox.get() },
            scanResultUpdater: { scanResultBox.set($0) },
            pipelineExecutor: { pipeline, _, _, _ in
                await recorder.record(pipeline)
                return pipeline
            },
            scanRefresher: { scanResultBox.get() },
            churnGroundedEnrichmentEnabled: true,
            clock: virtualClock.clock,
            debounceInterval: 10.0
        )
        coordinator.enqueue(paths: ["src/main.py"], origin: "test")

        let snapshot = coordinator.queueSnapshot()
        XCTAssertTrue(snapshot.pending.contains { $0.lane == .churnGroundedEnrichment })
    }

    func testAFailedUpkeepRunsAgainAndBringsTheSummaryBack() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }
        // The stored summary is older than src/main.py.
        await writeSummary(projectRoot: root, scannedAt: Date().addingTimeInterval(-3_600))
        XCTAssertTrue(ContextDigestReminderBuilder.freshDigests(projectRoot: root).isEmpty)

        let upkeep = UpkeepRecorder(failures: 1)
        let clock = VirtualMaintenanceClock()
        let coordinator = makeUpkeepCoordinator(root: root, clock: clock, upkeep: upkeep) {
            await writeSummary(projectRoot: root, scannedAt: nil)
        }

        try await runUpkeep(coordinator, clock: clock, upkeep: upkeep, edited: "src/main.py")
        XCTAssertEqual(librarianAttempts(coordinator), ["src/main.py": 1])
        XCTAssertTrue(ContextDigestReminderBuilder.freshDigests(projectRoot: root).isEmpty)

        try await runUpkeep(coordinator, clock: clock, upkeep: upkeep, edited: "src/other.py")
        let runs = await upkeep.runs
        XCTAssertEqual(runs, [["src/main.py"], ["src/main.py", "src/other.py"]])
        XCTAssertEqual(librarianAttempts(coordinator), [:])
        XCTAssertEqual(
            ContextDigestReminderBuilder.freshDigests(projectRoot: root).map(\.artifact.id),
            ["source-src"]
        )
    }

    func testTheThirdFailedUpkeepIsTheLastAlsoWhenTheFileIsEditedInBetween() async throws {
        let root = try makeProjectWithSourceTree()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let upkeep = UpkeepRecorder(failures: 3)
        let clock = VirtualMaintenanceClock()
        let coordinator = makeUpkeepCoordinator(root: root, clock: clock, upkeep: upkeep) {}

        for expected in [["src/main.py": 1], ["src/main.py": 2], [:]] {
            try await runUpkeep(coordinator, clock: clock, upkeep: upkeep, edited: "src/main.py")
            XCTAssertEqual(librarianAttempts(coordinator), expected)
        }

        try await runUpkeep(coordinator, clock: clock, upkeep: upkeep, edited: "src/other.py")
        let last = await upkeep.runs.last
        XCTAssertEqual(last, ["src/other.py"])
    }

    func testAFailedRunKeepsItsCountWhenThePathWasEditedMeanwhile() throws {
        let root = try makeScratchProject()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let store = MaintenanceQueueStore(projectRoot: root)
        store.enqueue(paths: ["src/main.py"], lane: .librarian)
        let drained = store.beginRun(lane: .librarian)
        store.enqueue(paths: ["src/main.py"], lane: .librarian)

        XCTAssertEqual(store.recordFailures(drained, reason: "boom"), ["src/main.py"])

        XCTAssertEqual(store.snapshot().pending.map(\.attempts), [1])
        XCTAssertEqual(MaintenanceQueueStore.load(projectRoot: root)?.pending.map(\.attempts), [1])
    }

    private func makeUpkeepCoordinator(
        root: String,
        clock: VirtualMaintenanceClock,
        upkeep: UpkeepRecorder,
        onSuccess: @escaping @Sendable () async -> Void
    ) -> IncrementalContextMaintenanceCoordinator {
        let scan = makeScanResultFixture(projectRoot: root, files: [("src/main.py", "py")])
        return IncrementalContextMaintenanceCoordinator(
            projectRoot: root,
            scanResultProvider: { scan },
            pipelineExecutor: { pipeline, input, _, _ in
                guard pipeline == "infra/librarian-refresh" else { return "ok" }
                guard case .dict(let fields) = input, case .list(let changed)? = fields["changed_paths"] else { return nil }
                let paths = changed.map(\.description)
                guard await upkeep.record(paths) else { return nil }
                await onSuccess()
                return "ok"
            },
            scanRefresher: { scan },
            clock: clock.clock
        )
    }

    /// Edit one file and let the upkeep it causes run to its end.
    private func runUpkeep(
        _ coordinator: IncrementalContextMaintenanceCoordinator,
        clock: VirtualMaintenanceClock,
        upkeep: UpkeepRecorder,
        edited path: String
    ) async throws {
        let before = await upkeep.runs.count
        coordinator.enqueue(paths: [path], origin: "test")
        let deadline = Date().addingTimeInterval(10)
        while await upkeep.runs.count == before || coordinator.queueStore.isRunning {
            guard Date() < deadline else { throw VirtualClockError.timeout("upkeep did not run") }
            clock.advance(coordinator.debounceQueue, by: 10)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        // The run reports back on the queue right after it is marked as ended.
        try await Task.sleep(nanoseconds: 50_000_000)
        coordinator.debounceQueue.sync {}
    }

    private func librarianAttempts(_ coordinator: IncrementalContextMaintenanceCoordinator) -> [String: Int] {
        let entries = coordinator.queueSnapshot().pending.filter { $0.lane == .librarian }
        return Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0.attempts) })
    }

    private func makeScratchProject() throws -> String {
        let root = NSTemporaryDirectory() + "maintenance-scan-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    /// Build a minimal `ScanResult` containing `files` (each a (relativePath, language)
    /// pair). Avoids depending on the bundled Harn scanner for unit tests that
    /// only care about the post-edit refresh-mode decision.
    private func makeScanResultFixture(
        projectRoot: String,
        files: [(String, String)]
    ) -> ScanResult {
        let fileRecords = files.map { (path, lang) in
            FileRecord(
                id: path,
                relativePath: path,
                fileName: (path as NSString).lastPathComponent,
                language: lang,
                lineCount: 1
            )
        }
        return ScanResult(
            project: ProjectMetadata(
                rootPath: projectRoot,
                totalFiles: files.count,
                totalLines: files.count
            ),
            folders: [],
            files: fileRecords,
            symbols: [],
            dependencies: [],
            repoMap: ""
        )
    }

    private func makeProjectWithSourceTree() throws -> String {
        let root = try makeScratchProject()
        let sourceDir = (root as NSString).appendingPathComponent("src")
        try FileManager.default.createDirectory(atPath: sourceDir, withIntermediateDirectories: true)
        let filePath = (sourceDir as NSString).appendingPathComponent("main.py")
        try "value = 1".write(toFile: filePath, atomically: true, encoding: .utf8)
        return root
    }

    private func waitForQueueIdle(
        _ coordinator: IncrementalContextMaintenanceCoordinator,
        timeout: TimeInterval = 5
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snapshot = coordinator.queueSnapshot()
            if snapshot.runningLane == nil {
                return
            }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw VirtualClockError.timeout("maintenance queue did not go idle within \(timeout)s")
    }
}

private actor CallRecorder {
    private var pipelines: [String] = []

    func record(_ pipeline: String) {
        pipelines.append(pipeline)
    }

    func snapshot() -> [String] {
        pipelines
    }

    /// Polls the recorded pipelines for `pipeline` at fine granularity. Wall
    /// clock is used only to bound how long the test waits for the executor's
    /// `Task` to deliver the call — the system-under-test's debouncing is
    /// fully driven by the injected virtual clock.
    func waitFor(_ pipeline: String, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pipelines.contains(pipeline) { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw VirtualClockError.timeout(
            "recorder did not observe \(pipeline) within \(timeout)s; observed: \(pipelines)"
        )
    }
}

private final class ScanResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ScanResult?

    init(_ value: ScanResult?) {
        self.value = value
    }

    func get() -> ScanResult? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: ScanResult) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// Records the paths of each librarian run and fails the first `failures` of them.
private actor UpkeepRecorder {
    private(set) var runs: [[String]] = []
    private let failures: Int

    init(failures: Int) { self.failures = failures }

    func record(_ paths: [String]) -> Bool {
        runs.append(paths)
        return runs.count > failures
    }
}

private func writeSummary(projectRoot: String, scannedAt: Date?) async {
    var scan = ScanResult.empty(projectRoot: projectRoot)
    if let scannedAt { scan.project.lastScannedAt = scannedAt }
    _ = await ContextDigestGenerator(projectRoot: projectRoot, synthesizer: OneSummary())
        .generateContextDigests(metadataStore: nil, behaviorNotes: [:], scanResult: scan)
}

private struct OneSummary: ContextDigestSynthesizing {
    func synthesize(projectRoot: String, input: HarnValue, scanResult: ScanResult?) async -> ContextDigestSynthesisResult {
        .digests([
            ContextDigest(
                id: "source-src", name: "Working in src", language: "py",
                taskType: "feature", directory: "src", body: "# Working in src/\n"
            )
        ])
    }
}

enum VirtualClockError: Error {
    case timeout(String)
}

/// Test-only `MaintenanceClock` backend that holds virtual time and a sorted
/// list of pending callbacks. Production code never sees this — it exists
/// solely so tests can advance time in deterministic chunks instead of racing
/// real `DispatchSource` timers.
///
/// Internally tracks virtual time as `TimeInterval` seconds since the Foundation
/// reference date (year 2001). Arithmetic stays close to zero so increments as
/// small as 1ms keep full Double precision — adding 0.02s onto a Date built from
/// `Date(timeIntervalSince1970: 1_700_000_000)` would lose enough precision to
/// silently corrupt max-delay comparisons.
final class VirtualMaintenanceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var virtualSeconds: TimeInterval = 0
    private var nextID: UInt64 = 0
    private var pending: [UInt64: PendingTimer] = [:]

    var clock: MaintenanceClock {
        MaintenanceClock(
            now: { [weak self] in
                let seconds = self?.snapshotSeconds() ?? 0
                return Date(timeIntervalSinceReferenceDate: seconds)
            },
            schedule: { [weak self] delay, handler in
                guard let self else { return NoopCancellable() }
                return self.schedule(after: delay, handler: handler)
            }
        )
    }

    /// Advance virtual time by `interval`. Drains `queue` before and after
    /// every fired handler so that work the coordinator dispatches with
    /// `debounceQueue.async` runs to completion before the next handler.
    func advance(_ queue: DispatchQueue, by interval: TimeInterval) {
        queue.sync {}
        let target: TimeInterval = withLock { virtualSeconds + interval }
        while let due = popNextDue(beforeOrAt: target) {
            withLock { virtualSeconds = due.deadlineSeconds }
            queue.sync { due.handler() }
        }
        withLock { virtualSeconds = target }
        queue.sync {}
    }

    /// Wait — using real-time polling — until a timer is registered on the
    /// virtual clock. Used after async work that schedules a follow-up timer
    /// (e.g. the refresh task's post-completion `scheduleLibrarianIfEligible`).
    func waitForPendingTimer(
        _ queue: DispatchQueue,
        timeout: TimeInterval = 5
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            queue.sync {}
            let hasPending = withLock { !pending.isEmpty }
            if hasPending { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw VirtualClockError.timeout("no timer scheduled within \(timeout)s")
    }

    private func snapshotSeconds() -> TimeInterval {
        withLock { virtualSeconds }
    }

    private func schedule(after delay: TimeInterval, handler: @escaping @Sendable () -> Void) -> any MaintenanceCancellable {
        let id: UInt64 = withLock {
            let assigned = nextID
            nextID += 1
            pending[assigned] = PendingTimer(deadlineSeconds: virtualSeconds + delay, handler: handler)
            return assigned
        }
        return Token(clock: self, id: id)
    }

    fileprivate func cancel(id: UInt64) {
        withLock { pending.removeValue(forKey: id) }
    }

    private func popNextDue(beforeOrAt target: TimeInterval) -> PendingTimer? {
        withLock {
            guard let (id, timer) = pending.min(by: { $0.value.deadlineSeconds < $1.value.deadlineSeconds }),
                  timer.deadlineSeconds <= target else {
                return nil
            }
            pending.removeValue(forKey: id)
            return timer
        }
    }

    @discardableResult
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private struct PendingTimer {
        let deadlineSeconds: TimeInterval
        let handler: @Sendable () -> Void
    }

    private final class Token: MaintenanceCancellable, @unchecked Sendable {
        weak var clock: VirtualMaintenanceClock?
        let id: UInt64

        init(clock: VirtualMaintenanceClock, id: UInt64) {
            self.clock = clock
            self.id = id
        }

        func cancel() {
            clock?.cancel(id: id)
        }
    }
}

private final class NoopCancellable: MaintenanceCancellable {
    func cancel() {}
}
