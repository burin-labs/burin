import XCTest
@testable import BurinCore

/// Receipt decoding and the workflow runner's real subprocess boundary.
final class HarnWorkflowRunReceiptRunnerTests: XCTestCase {
    func testDefaultWorkflowRunnerRetainsTimeoutDiagnostics() throws {
        let fixture = try SubprocessCaptureFixture(body: """
        assert sys.argv[1:3] == ["workflow", "run"]
        sys.stderr.write("partial-workflow-diagnostic")
        sys.stderr.flush()
        threading.Event().wait()
        """)
        defer { fixture.remove() }
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: fixture.directory.path)
        XCTAssertThrowsError(try HarnWorkflowRunReceiptRunner().runBundle(
            at: fixture.directory.path,
            projectRoot: fixture.directory.path,
            options: HarnWorkflowRunReceiptOptions(timeoutSeconds: 1),
            config: HarnVMConfig(binaryPath: fixture.executable.path)
        )) { error in
            guard case let .commandTimedOut(detail) = error as? HarnWorkflowRunReceiptError else {
                return XCTFail("Expected timeout, got \(error)")
            }
            XCTAssertTrue(detail.contains("workflow run"))
            XCTAssertTrue(detail.contains("partial-workflow-diagnostic"))
        }
    }

    func testWorkflowsWaitUntilTheFolderIsTrusted() throws {
        let scratch = try ScratchSpace()
        defer { scratch.cleanup() }
        let root = scratch.root.path
        let config = HarnVMConfig(binaryPath: scratch.writeExecutable(named: "harn").path, searchPATH: false)
        let launched = MutexBox(initialState: 0)
        let launcher: HarnWorkflowPreviewRunner.Launcher = { _ in
            launched.withLock { $0 += 1 }
            return .init(exitCode: 1, stdout: "", stderr: "ran")
        }
        scratch.write(named: "bundle.json", bytes: "{}")
        let attempts: [() throws -> Void] = [
            { _ = try HarnWorkflowPreviewRunner(launcher: launcher)
                .previewBundle(at: "bundle.json", projectRoot: root, config: config) },
            { _ = try HarnWorkflowPatchRunner(launcher: launcher)
                .validate(bundlePath: "bundle.json", patchPath: "bundle.json", projectRoot: root, config: config) },
            { _ = try HarnWorkflowRunReceiptRunner().runBundle(at: "missing", projectRoot: root, config: config) }
        ]

        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: root)
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) { XCTAssertTrue($0 is FolderNotTrusted, "\($0)") }
        }
        XCTAssertEqual(launched.withLock { $0 }, 0)

        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root)
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) { XCTAssertFalse($0 is FolderNotTrusted, "\($0)") }
        }
        XCTAssertEqual(launched.withLock { $0 }, 2)
    }

    /// The assistant names the folder a workflow runs for, so the session's own
    /// folder must be trusted as well.
    func testWorkflowsAskAboutTheSessionsFolderToo() async throws {
        let scratch = try ScratchSpace()
        let sessionRoot = scratch.root.path + "-session"
        addTeardownBlock { scratch.cleanup() }
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: scratch.root.path)
        WorkspaceTrustStore.shared.setTrustLevel(.untrusted, forProjectRoot: sessionRoot)
        let delegate = MinimalAgentDelegate()
        let context = AgentContext(projectRoot: sessionRoot, task: "test")
        context.hostCallbacks = HostCallbackRegistry()
        let server = HarnHostServer(
            context: context, environment: MinimalAgentEnvironment(projectRoot: sessionRoot), delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
        let handlers = server.workflowHostHandlers()
        for method in ["inspect_bundle", "inspect_proposal", "run_bundle", "shadow", "patch"] {
            let handler = try XCTUnwrap(handlers[method], method)
            let answer = try await handler(.object(["project_root": .string(scratch.root.path)]))
            XCTAssertEqual(
                answer.objectValue?["error"]?.stringValue, FolderNotTrusted().errorDescription, method
            )
        }
    }

    func testDecodesReceiptAndRendersCompactSummary() throws {
        let json = """
        {
          "schema_version": 1,
          "receipt_type": "harn.workflow_bundle.run",
          "bundle_id": "github-pr-monitor",
          "bundle_version": "1.0.0",
          "workflow_id": "pr_monitor_workflow",
          "workflow_version": 1,
          "graph_digest": "sha256:abcdef",
          "run_id": "bundle_run_pr_monitor_fixture",
          "trigger_id": "github-pr-updated",
          "event_ids": ["github:event:42"],
          "status": "completed",
          "executed_nodes": [
            {"node_id": "ingest", "kind": "action", "prompt_capsule": null, "status": "completed"},
            {"node_id": "wait_for_deploy", "kind": "waitpoint", "prompt_capsule": null, "status": "completed"},
            {"node_id": "query_logs", "kind": "action", "prompt_capsule": "query-logs", "status": "completed"},
            {"node_id": "notify", "kind": "notification", "prompt_capsule": null, "status": "completed"}
          ]
        }
        """
        let data = Data(json.utf8)
        let receipt = try JSONDecoder().decode(HarnWorkflowRunReceipt.self, from: data)
        XCTAssertEqual(receipt.bundleId, "github-pr-monitor")
        XCTAssertEqual(receipt.workflowId, "pr_monitor_workflow")
        XCTAssertEqual(receipt.runId, "bundle_run_pr_monitor_fixture")
        XCTAssertEqual(receipt.executedNodes.count, 4)
        XCTAssertEqual(receipt.executedNodes.first?.kind, "action")
        XCTAssertEqual(receipt.executedNodes[2].promptCapsule, "query-logs")

        let summary = receipt.compactText()
        XCTAssertTrue(summary.contains("Receipt harn.workflow_bundle.run"))
        XCTAssertTrue(summary.contains("Bundle github-pr-monitor v1.0.0"))
        XCTAssertTrue(summary.contains("Status completed, run bundle_run_pr_monitor_fixture"))
        XCTAssertTrue(summary.contains("- ingest [action] completed"))
        XCTAssertTrue(summary.contains("- query_logs [action] completed, prompt query-logs"))
    }

    func testRejectsInvalidJSON() {
        let data = Data("not json".utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HarnWorkflowRunReceipt.self, from: data))
    }

    #if !os(Windows)
    func testRunBundleDrainsLargeDiagnosticOutputBeforeExit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)
        let receipt = HarnWorkflowRunReceipt(
            schemaVersion: 1, receiptType: "harn.workflow_bundle.run",
            bundleId: "drain-probe", bundleVersion: "1", workflowId: "probe",
            workflowVersion: 1, graphDigest: "digest", runId: "drained",
            triggerId: nil, eventIds: [], status: "completed", executedNodes: []
        )
        let receiptJSON = try XCTUnwrap(String(data: JSONEncoder().encode(receipt), encoding: .utf8))
        let payload = "{\"schemaVersion\":1,\"ok\":true,\"data\":\(receiptJSON)}"
        let binary = root.appendingPathComponent("harn")
        try """
        #!/bin/sh
        [ "$1" = workflow ] && [ "$2" = run ] || exit 9
        printf '%s' '\(String(repeating: "x", count: 131072))' >&2
        printf '%s' '\(payload)'
        """.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let result = try HarnWorkflowRunReceiptRunner().runBundle(
            at: root.path, projectRoot: root.path,
            options: HarnWorkflowRunReceiptOptions(timeoutSeconds: 10),
            config: HarnVMConfig(binaryPath: binary.path)
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.receipt.runId, "drained")
    }
    #endif
}
