import BurinCore
import ViewInspector
import XCTest
@testable import BurinApp

@MainActor
final class HarnWorkflowPreviewViewTests: XCTestCase {
    func testWorkflowPreviewViewShowsGraphDiagnosticsAndRequirements() throws {
        let view = HarnWorkflowPreviewView(preview: Self.preview)
        let labels = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(labels.contains("github-pr-monitor"))
        XCTAssertTrue(labels.contains("pr_monitor_workflow v1"))
        XCTAssertTrue(labels.contains("Normalize PR event"))
        XCTAssertTrue(labels.contains("Wait for deploy"))
        XCTAssertTrue(labels.contains("delay should be at least 15 minutes"))
        XCTAssertTrue(labels.contains("setup profile default"))
        XCTAssertTrue(labels.contains { label in
            label.contains("flowchart TD")
                && label.contains("ingest --> wait_for_deploy")
                && label.contains("wait_for_deploy --> query_logs")
        })
    }

    private static let preview = HarnWorkflowPreview(
        schemaVersion: 1,
        bundleId: "github-pr-monitor",
        bundleVersion: "1.0.0",
        workflowId: "pr_monitor_workflow",
        workflowVersion: 1,
        graphDigest: "sha256:abc123",
        validation: HarnWorkflowPreviewValidation(
            valid: true,
            bundleId: "github-pr-monitor",
            workflowId: "pr_monitor_workflow",
            graphDigest: "sha256:abc123",
            errors: [],
            warnings: [
                HarnWorkflowPreviewDiagnostic(
                    severity: "warning",
                    path: "policy.catchup",
                    message: "delay should be at least 15 minutes",
                    nodeId: "query_logs"
                )
            ]
        ),
        triggers: [
            HarnWorkflowPreviewTrigger(
                id: "github-pr-updated",
                kind: "github",
                provider: "github",
                events: ["pull_request.opened"],
                schedule: nil,
                delay: nil,
                webhookPath: nil,
                mcpTool: nil,
                resumeKey: nil,
                nodeId: "ingest",
                metadata: [:]
            )
        ],
        connectors: [
            HarnWorkflowPreviewConnector(
                id: "github",
                providerId: "github",
                scopes: ["pull_requests:read"],
                setupRequired: true,
                statusRequired: true
            )
        ],
        environment: HarnWorkflowPreviewEnvironment(
            repoSetupProfile: "default",
            worktreePolicy: "host_managed",
            commandGates: ["make test"]
        ),
        nodes: [
            HarnWorkflowPreviewNode(
                id: "ingest",
                kind: "action",
                label: "Normalize PR event",
                promptCapsule: nil,
                triggerIds: ["github-pr-updated"],
                outgoing: ["wait_for_deploy"]
            ),
            HarnWorkflowPreviewNode(
                id: "wait_for_deploy",
                kind: "waitpoint",
                label: "Wait for deploy",
                promptCapsule: nil,
                triggerIds: [],
                outgoing: ["query_logs"]
            ),
            HarnWorkflowPreviewNode(
                id: "query_logs",
                kind: "action",
                label: "Query logs",
                promptCapsule: "query-logs",
                triggerIds: [],
                outgoing: []
            )
        ],
        edges: [
            HarnWorkflowPreviewEdge(from: "ingest", to: "wait_for_deploy", branch: nil, label: nil),
            HarnWorkflowPreviewEdge(from: "wait_for_deploy", to: "query_logs", branch: nil, label: nil)
        ]
    )
}
