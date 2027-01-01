import Foundation
import XCTest
@testable import BurinCore

final class HarnWorkflowPreviewTests: XCTestCase {
    func testDecodesHarnPreviewAndRendersCompactSummary() throws {
        let preview = try decodePreview()

        XCTAssertEqual(preview.bundleId, "github-pr-monitor")
        XCTAssertEqual(preview.triggers.map(\.id), ["github-pr-updated", "delay-log-check"])
        XCTAssertEqual(preview.connectors.first?.providerId, "github")
        XCTAssertEqual(preview.nodes.first(where: { $0.id == "wait_for_deploy" })?.category, .wait)
        XCTAssertEqual(preview.nodes.first(where: { $0.id == "notify" })?.category, .notification)
        XCTAssertEqual(preview.diagnosticsByNode["query_logs"]?.first?.message, "delay should be at least 15 minutes")

        let text = preview.compactText()
        XCTAssertTrue(text.contains("Workflow github-pr-monitor 1.0.0"))
        XCTAssertTrue(text.contains("- github-pr-updated [github], github, pull_request.opened"))
        XCTAssertTrue(text.contains("- query_logs [Action] Query logs -> notify"))
        XCTAssertTrue(text.contains("- warning policy.catchup node query_logs: delay should be at least 15 minutes"))
        XCTAssertTrue(text.contains("- github (github), setup, status, pull_requests:read, checks:read"))
    }

    func testRendersMermaidGraphWithStableEscaping() throws {
        let preview = try decodePreview()

        XCTAssertEqual(
            preview.mermaid(),
            """
            flowchart TD
              ingest["Normalize PR event\\\\nAction"]
              notify["Notify user\\\\nNotification"]
              query_logs["Query logs\\\\nAction"]
              wait_for_deploy["Wait for deploy\\\\nWait"]
              ingest --> wait_for_deploy
              query_logs --> notify
              wait_for_deploy --> query_logs
            """
        )
    }

    func testRunnerInvokesHarnWorkflowPreviewAndDecodesJSON() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-workflow-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempRoot.path)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let bundleURL = tempRoot.appendingPathComponent("github-pr-monitor.bundle.json")
        try Data(Self.fixture.utf8).write(to: bundleURL)

        let fakeHarnURL = tempRoot.appendingPathComponent("harn")
        // The launcher is mocked so this file is never executed; it just has to
        // pass FileManager.isExecutableFile so findHarnBinary returns the path.
        try Data().write(to: fakeHarnURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHarnURL.path)

        let captured = MutexBox<HarnWorkflowPreviewRunner.LaunchInvocation?>(initialState: nil)
        let runner = HarnWorkflowPreviewRunner(launcher: { invocation in
            captured.withLock { $0 = invocation }
            return HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 0,
                stdout: Self.envelope(Self.fixture),
                stderr: ""
            )
        })

        let preview = try runner.previewBundle(
            at: "github-pr-monitor.bundle.json",
            projectRoot: tempRoot.path,
            config: HarnVMConfig(binaryPath: fakeHarnURL.path, searchPATH: false)
        )

        XCTAssertEqual(preview.bundleId, "github-pr-monitor")
        XCTAssertEqual(preview.nodes.map(\.id).sorted(), ["ingest", "notify", "query_logs", "wait_for_deploy"])

        let invocation = try XCTUnwrap(captured.withLock { $0 })
        XCTAssertEqual(invocation.executable, fakeHarnURL.path)
        XCTAssertEqual(invocation.arguments, [
            "workflow",
            "preview",
            "--bundle",
            bundleURL.standardizedFileURL.path,
            "--json"
        ])
        XCTAssertEqual(invocation.currentDirectory, tempRoot.path)
    }

    func testRunnerSurfacesCommandFailureWithStderr() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-workflow-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: tempRoot.path)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let bundleURL = tempRoot.appendingPathComponent("github-pr-monitor.bundle.json")
        try Data(Self.fixture.utf8).write(to: bundleURL)

        let fakeHarnURL = tempRoot.appendingPathComponent("harn")
        try Data().write(to: fakeHarnURL)

        let runner = HarnWorkflowPreviewRunner(launcher: { _ in
            HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 2,
                stdout: "",
                stderr: "bundle missing trigger\n"
            )
        })

        XCTAssertThrowsError(try runner.previewBundle(
            at: "github-pr-monitor.bundle.json",
            projectRoot: tempRoot.path,
            config: HarnVMConfig(binaryPath: fakeHarnURL.path, searchPATH: false)
        )) { error in
            guard case let HarnWorkflowPreviewRunnerError.commandFailed(exitCode, stderr) = error else {
                XCTFail("Expected commandFailed, got \(error)")
                return
            }
            XCTAssertEqual(exitCode, 2)
            XCTAssertEqual(stderr, "bundle missing trigger")
        }
    }

    private func decodePreview() throws -> HarnWorkflowPreview {
        try JSONDecoder().decode(HarnWorkflowPreview.self, from: Data(Self.fixture.utf8))
    }

    private static func envelope(_ data: String) -> String {
        """
        {"schemaVersion":1,"ok":true,"data":\(data),"error":null,"warnings":[]}
        """
    }

    private static let fixture = """
    {
      "schema_version": 1,
      "bundle_id": "github-pr-monitor",
      "bundle_version": "1.0.0",
      "workflow_id": "pr_monitor_workflow",
      "workflow_version": 1,
      "graph_digest": "sha256:abc123",
      "validation": {
        "valid": true,
        "bundle_id": "github-pr-monitor",
        "workflow_id": "pr_monitor_workflow",
        "graph_digest": "sha256:abc123",
        "errors": [],
        "warnings": [
          {
            "severity": "warning",
            "path": "policy.catchup",
            "message": "delay should be at least 15 minutes",
            "node_id": "query_logs"
          }
        ]
      },
      "triggers": [
        {
          "id": "github-pr-updated",
          "kind": "github",
          "provider": "github",
          "events": ["pull_request.opened"],
          "schedule": null,
          "delay": null,
          "webhook_path": null,
          "mcp_tool": null,
          "resume_key": null,
          "node_id": "ingest",
          "metadata": {}
        },
        {
          "id": "delay-log-check",
          "kind": "delay",
          "provider": null,
          "events": [],
          "schedule": null,
          "delay": "PT10M",
          "webhook_path": null,
          "mcp_tool": null,
          "resume_key": null,
          "node_id": "query_logs",
          "metadata": {}
        }
      ],
      "connectors": [
        {
          "id": "github",
          "provider_id": "github",
          "scopes": ["pull_requests:read", "checks:read"],
          "setup_required": true,
          "status_required": true
        }
      ],
      "environment": {
        "repo_setup_profile": "default",
        "worktree_policy": "host_managed",
        "command_gates": ["make test"]
      },
      "nodes": [
        {
          "id": "ingest",
          "kind": "action",
          "label": "Normalize PR event",
          "prompt_capsule": null,
          "trigger_ids": ["github-pr-updated"],
          "outgoing": ["wait_for_deploy"]
        },
        {
          "id": "wait_for_deploy",
          "kind": "waitpoint",
          "label": "Wait for deploy",
          "prompt_capsule": null,
          "trigger_ids": [],
          "outgoing": ["query_logs"]
        },
        {
          "id": "query_logs",
          "kind": "action",
          "label": "Query logs",
          "prompt_capsule": "query-logs",
          "trigger_ids": ["delay-log-check"],
          "outgoing": ["notify"]
        },
        {
          "id": "notify",
          "kind": "notification",
          "label": "Notify user",
          "prompt_capsule": null,
          "trigger_ids": [],
          "outgoing": []
        }
      ],
      "edges": [
        { "from": "ingest", "to": "wait_for_deploy", "branch": null, "label": null },
        { "from": "wait_for_deploy", "to": "query_logs", "branch": null, "label": null },
        { "from": "query_logs", "to": "notify", "branch": null, "label": null }
      ]
    }
    """
}
