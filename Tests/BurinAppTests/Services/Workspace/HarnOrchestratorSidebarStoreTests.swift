import BurinCore
import XCTest
@testable import BurinApp

private final class TrustAnswer: @unchecked Sendable {
    var value = false
}

private actor MockHarnCLI {
    enum Mode {
        case json
        case legacy
        case jsonUnsupported
    }

    private(set) var invocations: [[String]] = []
    private let versionOutput: String
    private let mode: Mode
    private let inspectOutput: String
    private let dlqOutput: String
    private let replayOutput: String
    private let queueOutput: String
    private let trustOutput: String
    private let connectorStatusOutput: String
    private let runViewOutput: String?
    private let sqliteOutput: String?
    private let scriptOutput: String?

    init(
        versionOutput: String,
        mode: Mode,
        inspectOutput: String,
        dlqOutput: String,
        replayOutput: String,
        queueOutput: String = """
        {
          "dispatcher": { "stranded_envelopes": [] },
          "worker_queues": []
        }
        """,
        trustOutput: String = "[]",
        connectorStatusOutput: String = #"{"schemaVersion":1,"ok":true,"data":{"schema_version":1,"manifest":null,"connectors":[]},"error":null,"warnings":[]}"#,
        runViewOutput: String? = nil,
        sqliteOutput: String? = nil,
        scriptOutput: String? = nil
    ) {
        self.versionOutput = versionOutput
        self.mode = mode
        self.inspectOutput = inspectOutput
        self.dlqOutput = dlqOutput
        self.replayOutput = replayOutput
        self.queueOutput = queueOutput
        self.trustOutput = trustOutput
        self.connectorStatusOutput = connectorStatusOutput
        self.runViewOutput = runViewOutput
        self.sqliteOutput = sqliteOutput
        self.scriptOutput = scriptOutput
    }

    func run(
        binaryPath: String,
        arguments: [String],
        projectRoot: String,
        environment: [String: String]
    ) -> HarnSidebarCommandResult {
        invocations.append(arguments)

        if arguments == ["version"] {
            return HarnSidebarCommandResult(output: versionOutput, exitCode: 0)
        }

        if arguments.first == "-readonly" {
            let output = sqliteOutput ?? "unexpected sqlite invocation"
            let exitCode: Int32 = sqliteOutput == nil ? 1 : 0
            return HarnSidebarCommandResult(output: output, exitCode: exitCode)
        }

        if arguments.first == "run" {
            let output: String
            let exitCode: Int32
            if arguments.contains(where: { $0.contains("trust_query.harn") }) {
                output = trustOutput
                exitCode = 0
            } else {
                output = scriptOutput ?? "unexpected script invocation"
                exitCode = scriptOutput == nil ? 1 : 0
            }
            return HarnSidebarCommandResult(output: output, exitCode: exitCode)
        }

        if arguments == ["connect", "status", "--json"] {
            return HarnSidebarCommandResult(output: connectorStatusOutput, exitCode: 0)
        }

        if arguments.starts(with: ["runs", "view"]) {
            return HarnSidebarCommandResult(
                output: runViewOutput ?? "unexpected run view invocation",
                exitCode: runViewOutput == nil ? 1 : 0
            )
        }

        guard arguments.starts(with: ["orchestrator"]) else {
            return HarnSidebarCommandResult(output: "unexpected command", exitCode: 1)
        }

        switch arguments.dropFirst().first {
        case "inspect":
            return commandResult(for: inspectOutput, arguments: arguments)
        case "queue":
            return HarnSidebarCommandResult(output: queueOutput, exitCode: 0)
        case "dlq":
            return commandResult(for: dlqOutput, arguments: arguments)
        case "replay":
            return commandResult(for: replayOutput, arguments: arguments)
        default:
            return HarnSidebarCommandResult(output: "unexpected command", exitCode: 1)
        }
    }

    private func commandResult(
        for output: String,
        arguments: [String]
    ) -> HarnSidebarCommandResult {
        switch mode {
        case .json:
            guard arguments.contains("--json") else {
                return HarnSidebarCommandResult(output: "unexpected json flag state", exitCode: 1)
            }
        case .legacy:
            guard !arguments.contains("--json") else {
                return HarnSidebarCommandResult(output: "unexpected json flag state", exitCode: 1)
            }
        case .jsonUnsupported:
            if arguments.contains("--json") {
                return HarnSidebarCommandResult(
                    output: "error: Found argument '--json' which wasn't expected",
                    exitCode: 2
                )
            }
        }
        return HarnSidebarCommandResult(output: output, exitCode: 0)
    }
}

private final class NoopLocalNotificationDeliverer: LocalNotificationDelivering {
    func deliver(_ notification: LocalNotification) {}
}

@MainActor
final class HarnOrchestratorSidebarStoreTests: XCTestCase {
    override func setUp() async throws {
        HarnLogStream.shared.clear()
    }

    func testRefreshUsesJSONOutputForSupportedHarn() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = makeJSONModeCLI()
        let store = makeStore(projectRoot: projectRoot, cli: cli, isHealthy: true)
        store.configure(projectRoot: projectRoot.path)

        await store.refresh()

        XCTAssertEqual(store.triggers.count, 1)
        XCTAssertEqual(store.triggers.first?.id, "github-new-issue")
        XCTAssertEqual(store.triggers.first?.received, 5)
        XCTAssertEqual(store.runs.count, 1)
        XCTAssertEqual(store.runs.first?.eventId, "evt_json")
        XCTAssertEqual(store.runs.first?.traceID, "trace-json")
        XCTAssertEqual(store.runs.first?.runPath, ".harn-runs/run.json")
        XCTAssertEqual(store.dlqEntries.count, 1)
        XCTAssertEqual(store.dlqEntries.first?.id, "dlq_json")
        XCTAssertEqual(store.dlqEntries.first?.triggerId, "github-new-issue")
        XCTAssertEqual(store.strandedEnvelopes.first?.eventId, "evt_stranded")
        XCTAssertEqual(store.workerQueues.first?.queue, "github-new-issue")
        XCTAssertEqual(store.workerQueues.first?.ready, 2)
        XCTAssertEqual(store.trustRecords.count, 1)
        XCTAssertEqual(store.trustRecords.first?.id, "trust_json")
        XCTAssertEqual(store.connectorRecoveryRows.first?.actionLabel, "Grant access")
        XCTAssertEqual(store.connectorRecoveryRows.first?.statusLabel, "degraded")
        XCTAssertNil(store.lastError)

        if case .running(let bind) = store.runtimeState {
            XCTAssertEqual(bind, "127.0.0.1:7777")
        } else {
            XCTFail("expected running runtime state")
        }

        let invocations = await cli.invocations
        XCTAssertEqual(invocations.count, 6)
        XCTAssertEqual(invocations[0], ["version"])
        XCTAssertTrue(invocations[1].contains("--json"))
        XCTAssertTrue(invocations[2].starts(with: ["orchestrator", "queue"]))
        XCTAssertTrue(invocations[3].contains("--json"))
        XCTAssertEqual(invocations[4].first, "run")
        XCTAssertEqual(invocations[5], ["connect", "status", "--json"])
    }

    func testRunWaterfallLoadsOnlyPublicHarnExecutionEvidence() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = MockHarnCLI(
            versionOutput: "harn 0.10.125",
            mode: .json,
            inspectOutput: Fixtures.jsonInspectGithubNewIssue,
            dlqOutput: Fixtures.jsonDlqGithubNewIssue,
            replayOutput: Fixtures.jsonReplayGithubNewIssue,
            queueOutput: Fixtures.jsonQueueGithubNewIssue,
            trustOutput: Fixtures.jsonTrustSidebarAgent,
            connectorStatusOutput: Fixtures.jsonConnectorStatusGithubInaccessible,
            runViewOutput: Fixtures.publicRunViewEvidence
        )
        let store = makeStore(projectRoot: projectRoot, cli: cli, isHealthy: true)
        store.configure(projectRoot: projectRoot.path)
        await store.refresh()

        let run = try XCTUnwrap(store.runs.first)
        store.selectedRunID = run.id
        await store.ensureSpansLoaded(for: run)

        let evidence = try XCTUnwrap(store.selectedRunEvidence)
        XCTAssertEqual(evidence.executionId, "hxe-0123456789abcdef0123456789abcdef")
        XCTAssertEqual(evidence.flightRecording?.retainedEvents, 42)
        XCTAssertEqual(evidence.gaps.first?.code, "retention_failed")
        XCTAssertEqual(store.selectedRunSpans.map(\.name), ["dispatch"])
        XCTAssertEqual(store.selectedRunSpans.first?.events.map(\.name), ["model.start"])
        XCTAssertEqual(store.selectedRunSpans.first?.attributes["cost_usd"]?.doubleValue, 0.002)
        XCTAssertEqual(store.selectedRunSpanState, .loaded(traceID: "trace-json"))

        let invocations = await cli.invocations
        XCTAssertTrue(invocations.contains(["runs", "view", ".harn-runs/run.json", "--json"]))
        XCTAssertFalse(invocations.flatMap { $0 }.contains(where: { $0.contains("trace_spans.harn") }))
    }

    private func makeJSONModeCLI() -> MockHarnCLI {
        MockHarnCLI(
            versionOutput: "harn 0.7.22",
            mode: .json,
            inspectOutput: Fixtures.jsonInspectGithubNewIssue,
            dlqOutput: Fixtures.jsonDlqGithubNewIssue,
            replayOutput: Fixtures.jsonReplayGithubNewIssue,
            queueOutput: Fixtures.jsonQueueGithubNewIssue,
            trustOutput: Fixtures.jsonTrustSidebarAgent,
            connectorStatusOutput: Fixtures.jsonConnectorStatusGithubInaccessible
        )
    }

    func testHitlNotificationsUpdatePendingRequestsForConfiguredProject() async throws {
        let store = HarnOrchestratorSidebarStore(
            notificationManager: NotificationManager(localNotificationDeliverer: NoopLocalNotificationDeliverer())
        )
        let projectRoot = "/tmp/hitl-live"
        store.configure(projectRoot: projectRoot)

        let olderRequest = makeHitlRequest(id: "hitl-older", requestedAt: "2026-04-19T20:00:00Z")
        let newerRequest = makeHitlRequest(id: "hitl-newer", requestedAt: "2026-04-19T20:01:00Z")

        NotificationCenter.default.post(
            name: .hitlRequestArrived,
            object: nil,
            userInfo: [
                HitlNotificationUserInfoKey.projectRoot: "/tmp/other-project",
                HitlNotificationUserInfoKey.request: olderRequest
            ]
        )
        await Task.yield()
        XCTAssertTrue(store.hitlRequests.isEmpty)

        NotificationCenter.default.post(
            name: .hitlRequestArrived,
            object: nil,
            userInfo: [
                HitlNotificationUserInfoKey.projectRoot: projectRoot,
                HitlNotificationUserInfoKey.request: olderRequest
            ]
        )
        NotificationCenter.default.post(
            name: .hitlRequestArrived,
            object: nil,
            userInfo: [
                HitlNotificationUserInfoKey.projectRoot: projectRoot,
                HitlNotificationUserInfoKey.request: newerRequest
            ]
        )
        await Task.yield()

        XCTAssertEqual(store.hitlRequests.map(\.id), ["hitl-newer", "hitl-older"])
    }

    func testPanelRunsNothingUntilTheFolderIsTrusted() async throws {
        let trusted = TrustAnswer()
        let projectRoot = try makeProjectRoot()
        let cli = makeJSONModeCLI()
        let store = makeStore(
            projectRoot: projectRoot, cli: cli, isHealthy: true, trustsFolder: { _ in trusted.value }
        )
        store.configure(projectRoot: projectRoot.path)

        await store.refresh()
        await store.refreshTrust()
        await store.replay(eventID: "evt")
        await store.catchUpStrandedEnvelopes()
        await store.refreshSpans(for: "trace", runPath: "run.json", eventID: "evt")
        let run = HarnDispatchRun(
            id: "run", status: "running", kind: "dispatch_started", triggerId: "trigger",
            eventId: "evt", traceID: nil, runPath: nil, occurredAtMs: nil, attempt: nil,
            replayOfEventId: nil, error: nil, resultSummary: nil, rawJSON: "{}"
        )
        store.startTriggerTimeline(for: run)
        let before = await cli.invocations
        XCTAssertEqual(before, [])
        XCTAssertEqual(store.runtimeState, .unavailable(message: ProjectPrograms.needsTrustMessage))

        trusted.value = true
        await store.refresh()
        let after = await cli.invocations
        XCTAssertFalse(after.isEmpty)
        XCTAssertFalse(store.triggers.isEmpty)

        trusted.value = false
        await store.refresh()
        let last = await cli.invocations
        XCTAssertEqual(last, after)
        XCTAssertTrue(store.triggers.isEmpty)
    }

    func testLosingFolderTrustStopsTheOrchestratorAndItsPrograms() async throws {
        let projectRoot = try makeProjectRoot()
        let root = projectRoot.path
        defer { try? FileManager.default.removeItem(at: projectRoot) }
        // Stands in for Harn: starts a program that ignores a polite stop, then waits.
        let started = projectRoot.appendingPathComponent("started")
        let orchestrator = projectRoot.appendingPathComponent("orchestrator")
        try """
        #!/bin/sh
        /bin/sh -c 'trap "" TERM; while :; do /bin/sleep 1; done' &
        echo $! > "\(started.path)"
        wait
        """.write(to: orchestrator, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: orchestrator.path)
        let trust = WorkspaceTrustStore.shared
        trust.setTrustLevel(.trusted, forProjectRoot: root)
        let store = makeStore(
            projectRoot: projectRoot, cli: makeJSONModeCLI(), isHealthy: true,
            trustsFolder: { trust.allowsProjectPrograms(in: $0) }, binary: orchestrator.path
        )
        store.projectRoot = root
        Task { await store.startOrchestrator() }
        var program: Int32?
        for _ in 0..<200 where program == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
            program = (try? String(contentsOf: started, encoding: .utf8))
                .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let child = try XCTUnwrap(program)
        let process = try XCTUnwrap(store.startedOrchestrator?.process)

        store.stopIfTrustWasTakenAway(grace: 0.5)
        XCTAssertTrue(process.isRunning)
        XCTAssertEqual(kill(child, 0), 0)

        trust.setTrustLevel(.untrusted, forProjectRoot: root)
        store.stopIfTrustWasTakenAway(grace: 0.5)
        for _ in 0..<100 where process.isRunning || kill(child, 0) == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(process.isRunning)
        XCTAssertNotEqual(kill(child, 0), 0, "the programs it started stop too")
        XCTAssertNil(store.startedOrchestrator)
    }

    func testOlderHarnFallsBackToLegacyTextAndWarnsDevTools() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = MockHarnCLI(
            versionOutput: "harn 0.7.21",
            mode: .legacy,
            inspectOutput: """
            Triggers:
            - manual-replay provider=a2a-push kind=manual.trigger state=active version=2

            Connectors:
            - a2a-push bindings=1

            Snapshot:
            - status=running
            - bind=127.0.0.1:8787

            Recent dispatches:
            - dispatch_failed trigger=manual-replay event=evt_old attempt=2 replay_of=evt_prev
            """,
            dlqOutput: """
            DLQ:
            - dispatcher_dlq_depth=1
            - pending_entries=1
            - dlq_old binding=manual-replay event=evt_old error=network timeout
            """,
            replayOutput: """
            Replay result:
            - binding_id=manual-replay
            - binding_version=2
            - event_id=evt_replayed
            - status=dispatched
            - replay_of_event_id=evt_old
            - dlq_entry_id=dlq_old
            - error=-
            - result={"ok":true}
            """,
            trustOutput: "[]"
        )

        let store = makeStore(projectRoot: projectRoot, cli: cli, isHealthy: true)
        store.configure(projectRoot: projectRoot.path)

        await store.refresh()
        XCTAssertEqual(store.triggers.first?.id, "manual-replay")
        XCTAssertEqual(store.runs.first?.eventId, "evt_old")
        XCTAssertEqual(store.dlqEntries.first?.id, "dlq_old")

        await store.replay(entry: try XCTUnwrap(store.dlqEntries.first))

        let invocations = await cli.invocations
        XCTAssertEqual(invocations.count, 12)
        XCTAssertEqual(invocations[0], ["version"])
        XCTAssertFalse(invocations[1].contains("--json"))
        XCTAssertTrue(invocations[2].starts(with: ["orchestrator", "queue"]))
        XCTAssertFalse(invocations[3].contains("--json"))
        XCTAssertEqual(invocations[4].first, "run")
        XCTAssertEqual(invocations[5], ["connect", "status", "--json"])
        XCTAssertFalse(invocations[6].contains("--json"))
        XCTAssertFalse(invocations[6].contains("run"))
        XCTAssertFalse(invocations[7].contains("--json"))
        XCTAssertTrue(invocations[8].starts(with: ["orchestrator", "queue"]))
        XCTAssertFalse(invocations[9].contains("--json"))
        XCTAssertEqual(invocations[10].first, "run")
        XCTAssertEqual(invocations[11], ["connect", "status", "--json"])

        XCTAssertTrue(
            HarnLogStream.shared.entries.contains(where: {
                $0.level == .warn && $0.message.contains("using legacy text parsing")
            })
        )
        XCTAssertTrue(store.runs.contains(where: { $0.replayOfEventId == "evt_old" }))
    }

    func testUnsupportedJSONFlagFallsBackToLegacyTextAndWarnsDevTools() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = MockHarnCLI(
            versionOutput: "harn 0.7.22",
            mode: .jsonUnsupported,
            inspectOutput: """
            Triggers:
            - manual-replay provider=a2a-push kind=manual.trigger state=active version=2

            Connectors:
            - a2a-push bindings=1

            Snapshot:
            - status=running
            - bind=127.0.0.1:8787

            Recent dispatches:
            - dispatch_failed trigger=manual-replay event=evt_old attempt=2 replay_of=evt_prev
            """,
            dlqOutput: """
            DLQ:
            - dispatcher_dlq_depth=1
            - pending_entries=1
            - dlq_old binding=manual-replay event=evt_old error=network timeout
            """,
            replayOutput: """
            Replay result:
            - binding_id=manual-replay
            - binding_version=2
            - event_id=evt_replayed
            - status=dispatched
            - replay_of_event_id=evt_old
            - dlq_entry_id=dlq_old
            - error=-
            - result={"ok":true}
            """,
            trustOutput: "[]"
        )

        let store = makeStore(projectRoot: projectRoot, cli: cli, isHealthy: true)
        store.configure(projectRoot: projectRoot.path)

        await store.refresh()

        XCTAssertEqual(store.triggers.first?.id, "manual-replay")
        XCTAssertEqual(store.dlqEntries.first?.id, "dlq_old")

        let invocations = await cli.invocations
        XCTAssertEqual(invocations.count, 8)
        XCTAssertEqual(invocations[0], ["version"])
        XCTAssertTrue(invocations[1].contains("--json"))
        XCTAssertFalse(invocations[2].contains("--json"))
        XCTAssertTrue(invocations[3].starts(with: ["orchestrator", "queue"]))
        XCTAssertTrue(invocations[4].contains("--json"))
        XCTAssertFalse(invocations[5].contains("--json"))
        XCTAssertEqual(invocations[6].first, "run")
        XCTAssertEqual(invocations[7], ["connect", "status", "--json"])

        XCTAssertTrue(
            HarnLogStream.shared.entries.contains(where: {
                $0.level == .warn && $0.message.contains("rejected orchestrator --json")
            })
        )
    }

    func testRefreshDecodesFullPartialAndMissingFlowControlState() async throws {
        let projectRoot = try makeProjectRoot()
        let cli = makeFlowControlCLI()
        let store = makeStore(projectRoot: projectRoot, cli: cli, isHealthy: true)
        store.configure(projectRoot: projectRoot.path)

        await store.refresh()

        XCTAssertEqual(store.triggers.map(\.id), ["flow-full", "flow-partial", "flow-missing"])

        let full = try XCTUnwrap(store.triggers.first(where: { $0.id == "flow-full" }))
        XCTAssertEqual(full.flowControl?.mode, "rate_limit")
        XCTAssertEqual(full.flowControl?.throttleExpression, "tenant.id")
        XCTAssertEqual(full.flowControl?.priorityExpression, "payload.priority")
        XCTAssertEqual(full.flowControl?.maxConcurrent, 4)
        XCTAssertEqual(full.flowControl?.sortedQueueDepthByKey?.map(\.key), ["tenant_a", "tenant_b"])
        XCTAssertEqual(full.flowControl?.rateLimitUtilization?.count, 42)
        XCTAssertEqual(full.flowControl?.rateLimitUtilization?.limit, 100)
        XCTAssertEqual(try XCTUnwrap(full.flowControl?.costBudget?.usedUSD), 0.42, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(full.flowControl?.costBudget?.limitUSD), 1.0, accuracy: 0.0001)

        let partial = try XCTUnwrap(store.triggers.first(where: { $0.id == "flow-partial" }))
        XCTAssertEqual(partial.flowControl?.mode, "singleton")
        XCTAssertEqual(partial.flowControl?.maxConcurrent, 2)
        XCTAssertNil(partial.flowControl?.rateLimitUtilization)
        XCTAssertNil(partial.flowControl?.costBudget)
        XCTAssertNil(partial.flowControl?.queueDepthByKey)

        let missing = try XCTUnwrap(store.triggers.first(where: { $0.id == "flow-missing" }))
        XCTAssertNil(missing.flowControl)
    }

    private func makeFlowControlCLI() -> MockHarnCLI {
        MockHarnCLI(
            versionOutput: "harn 0.7.23",
            mode: .json,
            inspectOutput: Fixtures.jsonInspectFlowControlThreeBindings,
            dlqOutput: Fixtures.jsonDlqEmpty,
            replayOutput: Fixtures.jsonReplayFlowFull
        )
    }

    func testRefreshMergesApproximateFlowControlFromEventLogFallback() async throws {
        let projectRoot = try makeProjectRoot()
        let eventsDirectory = projectRoot.appendingPathComponent(".harn/orchestrator", isDirectory: true)
        try FileManager.default.createDirectory(at: eventsDirectory, withIntermediateDirectories: true)
        let eventLogPath = eventsDirectory.appendingPathComponent("events.sqlite")
        FileManager.default.createFile(atPath: eventLogPath.path, contents: Data())

        let cli = makeApproximateFlowCLI()
        let store = makeStore(
            projectRoot: projectRoot,
            cli: cli,
            isHealthy: true,
            sqliteBinaryResolver: { "/tmp/mock-sqlite3" }
        )
        store.configure(projectRoot: projectRoot.path)

        await store.refresh()

        let trigger = try XCTUnwrap(store.triggers.first(where: { $0.id == "flow-approx" }))
        XCTAssertEqual(trigger.flowControl?.mode, "rate_limit")
        XCTAssertEqual(trigger.flowControl?.maxConcurrent, 4)
        XCTAssertEqual(trigger.flowControl?.sortedQueueDepthByKey?.map(\.key), ["tenant_a", "tenant_b"])
        XCTAssertEqual(trigger.flowControl?.rateLimitUtilization?.count, 42)
        XCTAssertEqual(trigger.flowControl?.rateLimitUtilization?.limit, 100)
        XCTAssertTrue(trigger.flowControl?.rateLimitUtilization?.isApproximate ?? false)
        XCTAssertEqual(try XCTUnwrap(trigger.flowControl?.costBudget?.usedUSD), 0.42, accuracy: 0.0001)
        XCTAssertTrue(trigger.flowControl?.costBudget?.isApproximate ?? false)
        XCTAssertTrue(trigger.flowControl?.usesApproximation ?? false)

        let invocations = await cli.invocations
        XCTAssertEqual(invocations.count, 8)
        XCTAssertEqual(invocations[0], ["version"])
        XCTAssertTrue(invocations[1].starts(with: ["orchestrator", "inspect", "--json"]))
        XCTAssertEqual(invocations[2].first, "-readonly")
        XCTAssertEqual(invocations[3].first, "run")
        XCTAssertTrue(invocations[4].starts(with: ["orchestrator", "queue"]))
        XCTAssertTrue(invocations[5].starts(with: ["orchestrator", "dlq", "--json", "--list"]))
        XCTAssertEqual(invocations[6].first, "run")
        XCTAssertTrue(invocations[6].contains(where: { $0.contains("trust_query.harn") }))
        XCTAssertEqual(invocations[7], ["connect", "status", "--json"])
    }

    private func makeApproximateFlowCLI() -> MockHarnCLI {
        MockHarnCLI(
            versionOutput: "harn 0.7.23",
            mode: .json,
            inspectOutput: Fixtures.jsonInspectFlowApprox,
            dlqOutput: Fixtures.jsonDlqEmpty,
            replayOutput: Fixtures.jsonReplayFlowApprox,
            sqliteOutput: Fixtures.jsonSqliteRateLimitedApprox,
            scriptOutput: Fixtures.jsonScriptFlowApproxEnrichment
        )
    }

    private func makeProjectRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "package = \"sidebar-tests\"\n".write(
            to: root.appendingPathComponent("harn.toml"),
            atomically: true,
            encoding: .utf8
        )
        return root
    }

    private func makeStore(
        projectRoot: URL,
        cli: MockHarnCLI,
        isHealthy: Bool,
        trustsFolder: @escaping @Sendable (String) -> Bool = { _ in true },
        sqliteBinaryResolver: @escaping HarnOrchestratorSidebarStore.SQLiteBinaryResolver = { "/usr/bin/sqlite3" },
        binary: String = "/tmp/mock-harn"
    ) -> HarnOrchestratorSidebarStore {
        HarnOrchestratorSidebarStore(
            binaryResolver: { _ in binary },
            trustsFolder: trustsFolder,
            environmentProvider: { _ in [:] },
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            commandRunner: { binaryPath, arguments, projectRoot, environment in
                await cli.run(
                    binaryPath: binaryPath,
                    arguments: arguments,
                    projectRoot: projectRoot,
                    environment: environment
                )
            },
            healthProbe: { _ in isHealthy },
            sqliteBinaryResolver: sqliteBinaryResolver,
            notificationManager: NotificationManager(localNotificationDeliverer: NoopLocalNotificationDeliverer())
        )
    }

    private func makeHitlRequest(id: String, requestedAt: String) -> HitlRequestSummary {
        HitlRequestSummary(
            id: id,
            requestID: id,
            traceID: "trace-\(id)",
            kind: .approval,
            agentLabel: "BURIN Agent",
            title: "Approve \(id)",
            context: nil,
            requestedAt: ISO8601DateFormatter().date(from: requestedAt),
            reviewers: ["riley"],
            approversOnRecord: [],
            approvalQuorum: 1,
            dualControlThreshold: nil,
            dualControlTotalApprovers: nil,
            escalationRole: nil,
            rawPayload: "{}"
        )
    }
}

// MARK: - Test fixture JSON strings

private enum Fixtures {
    static let publicRunViewEvidence = """
    {
      "schema": "harn.run_view.v1",
      "schema_version": 1,
      "run": { "run_id": "run-json", "status": "completed" },
      "evidence": {
        "schema_version": 1,
        "execution_id": "hxe-0123456789abcdef0123456789abcdef",
        "trace_spans": [
          {
            "trace_id": "trace-json",
            "span_id": 7,
            "parent_span_id": null,
            "kind": "dispatch",
            "name": "dispatch",
            "start_ms": 10,
            "duration_ms": 25,
            "cost_usd": 0.002,
            "metadata": { "result.status": "ok" },
            "events": [
              {
                "name": "model.start",
                "time_unix_ms": 1000,
                "offset_ms": 4,
                "attributes": { "model": "test" }
              }
            ]
          }
        ],
        "flight_recording": {
          "schema_version": 1,
          "execution_id": "hxe-0123456789abcdef0123456789abcdef",
          "format": "harn.flight.v1+json",
          "content_hash": "blake3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
          "byte_length": 2048,
          "retained_events": 42,
          "dropped_events": 0,
          "value_policy": "omitted"
        },
        "gaps": [
          {
            "component": "transcript",
            "code": "retention_failed",
            "message": "Transcript retention was unavailable."
          }
        ]
      }
    }
    """

    static let jsonInspectGithubNewIssue = """
    {
      "snapshot": { "status": "running", "bind": "127.0.0.1:7777" },
      "bindings": [
        {
          "id": "github-new-issue",
          "provider": "github",
          "kind": "github.issue",
          "state": "active",
          "version": 3,
          "handler_kind": "workflow",
          "metrics": {
            "received": 5,
            "dispatched": 4,
            "failed": 1,
            "dlq": 1,
            "in_flight": 0,
            "last_received_ms": 1713556800000
          }
        }
      ],
      "activations": [
        { "provider": "github", "binding_count": 1 }
      ],
      "recent_dispatches": [
        {
          "kind": "dispatch_succeeded",
          "status": "succeeded",
          "occurred_at_ms": 1713556800000,
          "trigger_id": "github-new-issue",
          "event_id": "evt_json",
          "trace_id": "trace-json",
          "run_path": ".harn-runs/run.json",
          "attempt": 1,
          "result": { "ok": true }
        }
      ]
    }
    """

    static let jsonDlqGithubNewIssue = """
    {
      "dispatcher_dlq_depth": 1,
      "pending_entries": 1,
      "entries": [
        {
          "id": "dlq_json",
          "event_id": "evt_dlq",
          "binding_id": "github-new-issue",
          "provider": "github",
          "kind": "github.issue",
          "state": "pending",
          "error": "boom",
          "event": {
            "received_at": "2026-04-19T20:00:00Z",
            "provider_payload": { "issue": 123 }
          },
          "retry_history": [
            {
              "attempt": 1,
              "at": "2026-04-19T20:01:00Z",
              "status": "failed",
              "error": "boom"
            }
          ]
        }
      ]
    }
    """

    static let jsonReplayGithubNewIssue = """
    {
      "binding_id": "github-new-issue",
      "binding_version": 3,
      "event_id": "evt_replayed",
      "status": "dispatched",
      "replay_of_event_id": "evt_dlq",
      "dlq_entry_id": "dlq_json",
      "result": { "ok": true }
    }
    """

    static let jsonQueueGithubNewIssue = """
    {
      "dispatcher": {
        "stranded_envelopes": [
          {
            "inbox_offset": 9,
            "event_id": "evt_stranded",
            "trigger_id": "github-new-issue",
            "binding_version": 3,
            "provider": "github",
            "kind": "github.issue",
            "received_at": "2026-04-19T20:03:00Z"
          }
        ]
      },
      "worker_queues": [
        { "queue": "github-new-issue", "ready": 2, "in_flight": 1 }
      ]
    }
    """

    static let jsonTrustSidebarAgent = """
    [
      {
        "schema": "opentrustgraph/v0",
        "record_id": "trust_json",
        "agent": "sidebar-agent",
        "action": "tool.exec.swift_test",
        "approver": null,
        "outcome": "success",
        "trace_id": "trace_json",
        "autonomy_tier": "act_auto",
        "timestamp": "2026-04-19T20:02:00Z",
        "cost_usd": 0.14,
        "metadata": { "suite": "sidebar" }
      }
    ]
    """

    static let jsonConnectorStatusGithubInaccessible = """
    {
      "schemaVersion": 1,
      "ok": true,
      "data": {
        "schema_version": 1,
        "manifest": "/tmp/harn.toml",
        "connectors": [
          {
            "id": "github",
            "installed": true,
            "usable": false,
            "status": "inaccessible_resource",
            "reason": "repository is not accessible",
            "auth_type": "github_app",
            "flow": "browser",
            "required_scopes": ["contents:read"],
            "missing_scopes": [],
            "required_secrets": [],
            "missing_secrets": [],
            "health_checks": [],
            "recovery": {
              "inaccessible_resource": "Confirm the GitHub App installation can access the target organization or repository."
            }
          }
        ]
      },
      "error": null,
      "warnings": []
    }
    """

    static let jsonInspectFlowControlThreeBindings = """
    {
      "snapshot": { "status": "running", "bind": "127.0.0.1:7777" },
      "bindings": [
        {
          "id": "flow-full",
          "provider": "github",
          "kind": "github.issue",
          "state": "active",
          "version": 3,
          "handler_kind": "workflow",
          "metrics": {
            "received": 5,
            "dispatched": 4,
            "failed": 1,
            "dlq": 1,
            "in_flight": 2,
            "last_received_ms": 1713556800000
          },
          "flow_control": {
            "mode": "rate_limit",
            "throttle_expr": "tenant.id",
            "rate_limit_expr": "tenant.id",
            "debounce_expr": "repo.full_name",
            "singleton_expr": "issue.id",
            "batch_expr": "tenant.id",
            "priority_expr": "payload.priority",
            "max_concurrent": 4,
            "queue_depth_by_key": { "tenant_a": 3, "tenant_b": 1 },
            "rate_limit_util": { "window_sec": 60, "count": 42, "limit": 100 },
            "cost_budget": { "limit_usd": 1.0, "used_usd": 0.42 }
          }
        },
        {
          "id": "flow-partial",
          "provider": "slack",
          "kind": "slack.message",
          "state": "active",
          "version": 1,
          "handler_kind": "workflow",
          "metrics": { "received": 2, "dispatched": 2, "failed": 0, "dlq": 0, "in_flight": 1 },
          "flow_control": { "mode": "singleton", "max_concurrent": 2 }
        },
        {
          "id": "flow-missing",
          "provider": "linear",
          "kind": "linear.issue",
          "state": "active",
          "version": 1,
          "handler_kind": "workflow",
          "metrics": { "received": 1, "dispatched": 1, "failed": 0, "dlq": 0, "in_flight": 0 }
        }
      ],
      "activations": [ { "provider": "github", "binding_count": 3 } ],
      "recent_dispatches": []
    }
    """

    static let jsonDlqEmpty = """
    { "dispatcher_dlq_depth": 0, "pending_entries": 0, "entries": [] }
    """

    static let jsonReplayFlowFull = """
    {
      "binding_id": "flow-full",
      "binding_version": 3,
      "event_id": "evt_replayed",
      "status": "dispatched"
    }
    """

    static let jsonInspectFlowApprox = """
    {
      "snapshot": { "status": "running", "bind": "127.0.0.1:7777" },
      "bindings": [
        {
          "id": "flow-approx",
          "provider": "github",
          "kind": "github.issue",
          "state": "active",
          "version": 3,
          "handler_kind": "workflow",
          "metrics": {
            "received": 5,
            "dispatched": 4,
            "failed": 0,
            "dlq": 0,
            "in_flight": 2
          },
          "flow_control": { "mode": "rate_limit", "max_concurrent": 4 }
        }
      ],
      "activations": [ { "provider": "github", "binding_count": 1 } ],
      "recent_dispatches": []
    }
    """

    static let jsonReplayFlowApprox = """
    {
      "binding_id": "flow-approx",
      "binding_version": 3,
      "event_id": "evt_replayed",
      "status": "dispatched"
    }
    """

    static let jsonSqliteRateLimitedApprox = """
    {
      "now_ms": 1713556800000,
      "window_seconds": 60,
      "events": [
        {
          "kind": "trigger.rate_limited",
          "payload": { "binding_id": "flow-approx", "queue_key": "tenant_a", "cost_usd": 0.12 },
          "headers": {},
          "occurred_at_ms": 1713556799000
        }
      ]
    }
    """

    static let jsonScriptFlowApproxEnrichment = """
    {
      "triggers": {
        "flow-approx": {
          "queue_depth_by_key": { "tenant_a": 2, "tenant_b": 1 },
          "rate_limit_util": { "window_sec": 60, "count": 42, "limit": 100 },
          "cost_budget": { "used_usd": 0.42 }
        }
      }
    }
    """
}
