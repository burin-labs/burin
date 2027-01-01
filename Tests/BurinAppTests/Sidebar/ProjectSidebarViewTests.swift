#if DEBUG // uses applyTestState, which release builds leave out
import Foundation
import SwiftUI
import ViewInspector
import XCTest
@testable import BurinApp
@testable import BurinCore
import AcceptanceSupport

@MainActor
final class ProjectSidebarViewTests: XCTestCase {
    func testWorkflowCenterRendersLocalRunAndCatchupState() throws {
        let store = HarnOrchestratorSidebarStore()
        let trigger = HarnTriggerSummary(
            id: "nightly-report",
            provider: "cron",
            kind: "cron.schedule",
            state: "active",
            version: 1,
            handlerKind: "workflow",
            received: 3,
            dispatched: 2,
            failed: 0,
            dlq: 0,
            inFlight: 1,
            lastReceivedMs: 1_713_556_800_000,
            flowControl: nil,
            rawJSON: "{}"
        )
        let run = HarnDispatchRun(
            id: "evt_running:1713556800000",
            status: "running",
            kind: "dispatch_started",
            triggerId: "nightly-report",
            eventId: "evt_running",
            traceID: nil,
            runPath: nil,
            occurredAtMs: 1_713_556_800_000,
            attempt: 1,
            replayOfEventId: nil,
            error: nil,
            resultSummary: nil,
            rawJSON: "{}"
        )
        let envelope = HarnStrandedEnvelope(
            inboxOffset: 7,
            eventId: "evt_missed",
            triggerId: "nightly-report",
            bindingVersion: 1,
            provider: "cron",
            kind: "cron.schedule",
            receivedAt: "2026-05-09T12:00:00Z",
            rawJSON: "{}"
        )
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:7777"),
            triggers: [trigger],
            runs: [run],
            strandedEnvelopes: [envelope],
            workerQueues: [
                HarnWorkerQueueSummary(queue: "triage", ready: 4, inFlight: 1, rawJSON: "{}")
            ]
        )

        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .workflowCenter)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        let buttons = try view.inspect().findAll(ViewType.Button.self)

        XCTAssertTrue(labels.contains("Scheduled Workflows"))
        XCTAssertTrue(labels.contains("nightly-report"))
        XCTAssertTrue(labels.contains("Catchup"))
        XCTAssertTrue(labels.contains(where: { $0.contains("evt_missed") }))
        XCTAssertTrue(labels.contains("Worker Queues"))
        XCTAssertTrue(labels.contains("triage"))
        XCTAssertFalse(buttons.isEmpty)
    }

    func testDlqSectionShowsEmptyStateAndStartButtonWhenNotRunning() throws {
        let store = HarnOrchestratorSidebarStore()
        store.applyTestState(runtimeState: .notRunning(bind: nil))

        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .dlq)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        let buttons = try view.inspect().findAll(ViewType.Button.self)

        XCTAssertTrue(labels.contains("No DLQ entries"))
        XCTAssertFalse(buttons.isEmpty)
    }

    func testDlqSectionRendersSelectedEntryDetail() throws {
        let store = HarnOrchestratorSidebarStore()
        let entry = HarnDlqEntry(
            id: "dlq_123",
            eventId: "evt_123",
            triggerId: "manual-replay",
            provider: "a2a-push",
            kind: "manual.trigger",
            state: "pending",
            error: "boom",
            errorClass: "unknown",
            receivedAt: "2026-04-19T20:00:00Z",
            attemptCount: 2,
            payloadPretty: "{\n  \"task_id\": \"123\"\n}",
            eventPretty: "{\n  \"id\": \"evt_123\"\n}",
            retryHistory: [
                HarnDlqAttempt(
                    id: "1",
                    attempt: 1,
                    at: "2026-04-19T20:00:00Z",
                    status: "dlq",
                    error: "boom"
                )
            ],
            rawJSON: "{}"
        )
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:8080"),
            dlqEntries: [entry],
            selectedDlqEntryID: entry.id
        )

        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .dlq)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        let buttons = try view.inspect().findAll(ViewType.Button.self)

        XCTAssertTrue(labels.contains("manual-replay"))
        XCTAssertTrue(labels.contains("Payload"))
        XCTAssertTrue(labels.contains("Attempt history"))
        XCTAssertFalse(buttons.isEmpty)
    }

    func testTriggerSectionRendersSelectedTriggerDetail() throws {
        let store = HarnOrchestratorSidebarStore()
        let trigger = HarnTriggerSummary(
            id: "github-new-issue",
            provider: "github",
            kind: "github.issue",
            state: "active",
            version: 3,
            handlerKind: "workflow",
            received: 5,
            dispatched: 4,
            failed: 1,
            dlq: 1,
            inFlight: 0,
            lastReceivedMs: 1_713_556_800_000,
            flowControl: HarnTriggerFlowControl(
                mode: "singleton",
                throttleExpression: nil,
                rateLimitExpression: nil,
                debounceExpression: nil,
                singletonExpression: "issue.id",
                batchExpression: nil,
                priorityExpression: nil,
                maxConcurrent: 4,
                queueDepthByKey: nil,
                rateLimitUtilization: nil,
                costBudget: nil,
                usesApproximation: false
            ),
            rawJSON: "{\n  \"id\": \"github-new-issue\"\n}"
        )
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:7777"),
            triggers: [trigger],
            selectedTriggerID: trigger.id
        )

        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .triggers)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(labels.contains("github-new-issue"))
        XCTAssertTrue(labels.contains("Snapshot"))
        XCTAssertTrue(labels.contains("Received"))
        XCTAssertTrue(labels.contains("Flow Control"))
        XCTAssertTrue(labels.contains("0 / 4"))
        XCTAssertTrue(labels.contains("—"))
    }

    func testRunSectionRendersSelectedRunDetail() throws {
        let store = HarnOrchestratorSidebarStore()
        let run = HarnDispatchRun(
            id: "evt_json:1713556800000",
            status: "succeeded",
            kind: "dispatch_succeeded",
            triggerId: "github-new-issue",
            eventId: "evt_json",
            traceID: "trace-json",
            runPath: ".harn-runs/run.json",
            occurredAtMs: 1_713_556_800_000,
            attempt: 1,
            replayOfEventId: nil,
            error: nil,
            resultSummary: "{\n  \"ok\": true\n}",
            rawJSON: "{\n  \"event_id\": \"evt_json\"\n}"
        )
        store.applyTestState(
            runtimeState: .running(bind: "127.0.0.1:7777"),
            runs: [run],
            selectedRunID: run.id
        )
        var evidence = HarnExecutionEvidenceRecord()
        evidence.executionId = "hxe-0123456789abcdef0123456789abcdef"
        evidence.flightRecording = HarnFlightRecordingArtifact(
            schemaVersion: 1, executionId: "hxe-0123456789abcdef0123456789abcdef", format: "json",
            contentHash: "", byteLength: 0, retainedEvents: 42, droppedEvents: 3, valuePolicy: .omitted
        )
        var gap = HarnRunEvidenceGapRecord()
        gap.component = "transcript"
        gap.code = "retention_failed"
        gap.message = "Unavailable"
        evidence.gaps = [gap]
        store.evidenceByTraceID["trace-json"] = evidence

        let view = HarnSidebarSectionView(store: store, proposalStore: WorkflowProposalSidebarStore(), section: .runs)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        let buttons = try view.inspect().findAll(ViewType.Button.self)

        XCTAssertTrue(labels.contains("github-new-issue"))
        XCTAssertTrue(labels.contains("Replay event"))
        XCTAssertTrue(labels.contains("Execution evidence"))
        XCTAssertTrue(labels.contains("hxe-0123456789abcdef0123456789abcdef"))
        XCTAssertTrue(labels.contains("42 events retained, 3 dropped"))
        XCTAssertTrue(labels.contains("Evidence gap, transcript"))
        XCTAssertTrue(labels.contains("retention_failed: Unavailable"))
        XCTAssertTrue(labels.contains("Raw event"))
        XCTAssertFalse(buttons.isEmpty)
    }

    func testTasksTabRendersTaskSurface() throws {
        let projectRoot = try makeProjectRoot()
        let childRunURL = projectRoot.appendingPathComponent("child-run.json")
        let rootRunURL = projectRoot.appendingPathComponent("root-run.json")

        try """
        {
          "schema": "harn.run_view.v1",
          "schema_version": 1,
          "run": {
            "run_id": "child-1",
            "run_path": "\(childRunURL.path)",
            "status": "completed",
            "task": "Patch Foo.swift"
          },
          "visible_text": "Patched Foo.swift and verified the fix.",
          "transcript": {
            "present": true,
            "message_count": 2,
            "event_count": 1,
            "summary": "Patched Foo.swift"
          },
          "artifacts": [
            {
              "id": "artifact-1",
              "kind": "workspace_file",
              "title": "Foo.swift",
              "preview": "patched file"
            }
          ],
          "metadata": {
            "artifact_count": 1
          }
        }
        """.write(to: childRunURL, atomically: true, encoding: .utf8)

        try """
        {
          "schema": "harn.run_view.v1",
          "schema_version": 1,
          "run": {
            "run_id": "root-1",
            "run_path": "\(rootRunURL.path)",
            "status": "completed",
            "task": "Root task",
            "child_runs": [
              {
                "worker_id": "worker-1",
                "worker_name": "Fixer",
                "task": "Patch Foo.swift",
                "status": "completed",
                "run_id": "child-1",
                "run_path": "child-run.json"
              }
            ]
          },
          "metadata": {
            "child_run_count": 1
          }
        }
        """.write(to: rootRunURL, atomically: true, encoding: .utf8)

        let taskStore = BackgroundTaskStore()
        taskStore.restore(trace: nil, runRecordPath: rootRunURL.path, projectRoot: projectRoot.path)
        let fileSystem = FileSystemModel()
        fileSystem.rootPath = projectRoot.path
        fileSystem.projectName = projectRoot.lastPathComponent

        let view = ProjectSidebarView(
            fileSystem: fileSystem,
            selectedFilePath: .constant(nil),
            highlightedDirectoryPath: .constant(nil),
            orchestratorStore: HarnOrchestratorSidebarStore(),
            proposalStore: WorkflowProposalSidebarStore(),
            taskStore: taskStore,
            crystallizationStore: CrystallizationInboxStore(),
            sliceService: FlowSliceService(),
            selectedTab: .constant(.tasks)
        )

        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertTrue(labels.contains("Background sessions"))
        XCTAssertTrue(labels.contains("Fixer"))
        XCTAssertTrue(labels.contains("Artifacts"))
    }

    func testSidebarSectionsRenderCLIBackedData() async throws {
        let store = try await makeCLIBackedStore()

        let triggerLabels = try HarnSidebarSectionView(
            store: store,
            proposalStore: WorkflowProposalSidebarStore(),
            section: .triggers
        )
        .inspect()
        .findAll(ViewType.Text.self)
        .compactMap { try? $0.string() }
        XCTAssertTrue(triggerLabels.contains("github-new-issue"))
        XCTAssertTrue(triggerLabels.contains("Received"))

        let runLabels = try HarnSidebarSectionView(
            store: store,
            proposalStore: WorkflowProposalSidebarStore(),
            section: .runs
        )
        .inspect()
        .findAll(ViewType.Text.self)
        .compactMap { try? $0.string() }
        XCTAssertTrue(runLabels.contains("evt_json"))
        XCTAssertTrue(runLabels.contains("Replay event"))

        let dlqLabels = try HarnSidebarSectionView(
            store: store,
            proposalStore: WorkflowProposalSidebarStore(),
            section: .dlq
        )
        .inspect()
        .findAll(ViewType.Text.self)
        .compactMap { try? $0.string() }
        XCTAssertTrue(dlqLabels.contains("evt_dlq"))
        XCTAssertTrue(dlqLabels.contains("Attempt history"))
    }

    private func makeCLIBackedStore() async throws -> HarnOrchestratorSidebarStore {
        let projectRoot = try makeProjectRoot()
        let cli = SidebarMockHarnCLI(
            versionOutput: "harn 0.7.23",
            inspectOutput: Self.cliInspectOutput,
            dlqOutput: Self.cliDlqOutput
        )
        let store = HarnOrchestratorSidebarStore(
            binaryResolver: { _ in "/tmp/mock-harn" },
            trustsFolder: { _ in true },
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
            healthProbe: { _ in true }
        )
        store.configure(projectRoot: projectRoot.path)
        await store.refresh()
        return store
    }

    private static let cliInspectOutput = """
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
          "attempt": 1,
          "result": { "ok": true }
        }
      ]
    }
    """

    private static let cliDlqOutput = """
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
}

typealias SidebarMockHarnCLI = SidebarHarnCLIMock
#endif
