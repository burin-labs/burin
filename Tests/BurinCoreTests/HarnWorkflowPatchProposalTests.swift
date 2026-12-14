import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinCore

final class HarnWorkflowPatchProposalTests: XCTestCase {
    // MARK: - Validation report decoding

    func testDecodesValidPatchReport() throws {
        let report = try Self.loadReport(named: "pr-monitor-verifier.validation")

        XCTAssertEqual(report.patchId, "pr-monitor-verifier-001")
        XCTAssertEqual(report.bundleId, "pr-monitor")
        XCTAssertTrue(report.valid)
        XCTAssertTrue(report.applyErrors.isEmpty)
        XCTAssertTrue(report.bundleValidation.valid)
        XCTAssertEqual(report.graphDiff.addedNodes, ["repair_logs", "verify_logs"])
        XCTAssertEqual(report.graphDiff.addedEdges.count, 4)
        XCTAssertTrue(report.graphDiff.addedEdges.contains(where: { $0.from == "verify_logs" && $0.to == "notify" && $0.branch == "verify_pass" }))
        XCTAssertEqual(report.graphDiff.updatedCapsules, ["verify-logs"])
        XCTAssertTrue(report.capabilityDelta.widening.isEmpty)
        XCTAssertFalse(report.widensParentCeiling)
        XCTAssertEqual(report.graphExport.graphId, "pr_monitor_workflow")
        XCTAssertNotNil(report.graphExport.mermaid)
        XCTAssertGreaterThan(report.graphExport.nodes.count, 0)
        XCTAssertGreaterThan(report.graphExport.edges.count, 0)
    }

    func testDecodesCeilingViolationReport() throws {
        let report = try Self.loadReport(named: "pr-monitor-verifier.ceiling-violation")

        XCTAssertFalse(report.valid)
        XCTAssertTrue(report.widensParentCeiling)
        XCTAssertEqual(report.capabilityDelta.widening.count, 1)
        let widening = try XCTUnwrap(report.capabilityDelta.widening.first)
        XCTAssertEqual(widening.kind, "side_effect_level")
        XCTAssertTrue(widening.detail.contains("'process_exec' exceeds parent ceiling 'read_only'"))
        XCTAssertNotNil(report.capabilityDelta.parent)
        XCTAssertEqual(report.capabilityDelta.parent?.sideEffectLevel, "read_only")
    }

    func testDecodesApplyErrorReport() throws {
        let report = try Self.loadReport(named: "pr-monitor-duplicate.validation")

        XCTAssertFalse(report.valid)
        XCTAssertEqual(report.applyErrors.count, 1)
        let error = try XCTUnwrap(report.applyErrors.first)
        XCTAssertEqual(error.opIndex, 0)
        XCTAssertEqual(error.op, "insert_node")
        XCTAssertEqual(error.nodeId, "ingest")
        XCTAssertTrue(error.message.contains("workflow already contains node ingest"))
    }

    func testCompactTextRendersWideningHeader() throws {
        let report = try Self.loadReport(named: "pr-monitor-verifier.ceiling-violation")
        let text = report.compactText()

        XCTAssertTrue(text.contains("Workflow patch pr-monitor-verifier-001 → bundle pr-monitor"))
        XCTAssertTrue(text.contains("Status: invalid"))
        XCTAssertTrue(text.contains("Capability widening (REJECTED)"))
        XCTAssertTrue(text.contains("[side_effect_level] side_effect_level 'process_exec' exceeds parent ceiling 'read_only'"))
        // No `Capability delta` block when widening is present (the
        // widening list takes its place).
        XCTAssertFalse(text.contains("\nCapability delta\n"))
    }

    func testCompactTextRendersGraphDiffForValidPatch() throws {
        let report = try Self.loadReport(named: "pr-monitor-verifier.validation")
        let text = report.compactText()

        XCTAssertTrue(text.contains("Workflow patch pr-monitor-verifier-001 → bundle pr-monitor"))
        XCTAssertTrue(text.contains("Status: valid"))
        XCTAssertTrue(text.contains("Bundle validation: valid, graph sha256:"))
        XCTAssertTrue(text.contains("- added nodes: repair_logs, verify_logs"))
        XCTAssertTrue(text.contains("- added edge: verify_logs → notify [verify_pass]"))
        XCTAssertTrue(text.contains("- updated capsules: verify-logs"))
        XCTAssertFalse(text.contains("Apply errors"))
    }

    func testCompactTextRendersApplyErrors() throws {
        let report = try Self.loadReport(named: "pr-monitor-duplicate.validation")
        let text = report.compactText()

        XCTAssertTrue(text.contains("Apply errors"))
        XCTAssertTrue(text.contains("- [insert_node #0] workflow.nodes.ingest: workflow already contains node ingest"))
    }

    // MARK: - Capability delta summary

    func testCapabilityDeltaSummaryListsAddedAxes() {
        let delta = HarnWorkflowPatchCapabilityDelta(
            before: HarnWorkflowCapabilityPolicy(
                tools: ["search"],
                capabilities: ["workspace": ["read_text"]],
                workspaceRoots: [],
                sideEffectLevel: "read_only",
                recursionLimit: nil
            ),
            after: HarnWorkflowCapabilityPolicy(
                tools: ["search", "edit"],
                capabilities: ["workspace": ["read_text", "write_text"]],
                workspaceRoots: ["/tmp/x"],
                sideEffectLevel: "workspace_write",
                recursionLimit: nil
            ),
            parent: nil,
            addedTools: ["edit"],
            addedCapabilities: ["workspace": ["write_text"]],
            raisedSideEffectLevel: "workspace_write",
            addedWorkspaceRoots: ["/tmp/x"],
            addedConnectorScopes: ["github": ["pull_requests:write"]],
            addedCommandGates: ["make test"],
            raisedAutonomyTier: "supervised",
            widening: []
        )

        let summary = delta.summaryLines
        XCTAssertEqual(summary, [
            "added tools: edit",
            "added capability workspace: write_text",
            "raised side-effect level: read_only → workspace_write",
            "added workspace roots: /tmp/x",
            "added connector github: pull_requests:write",
            "added command gates: make test",
            "raised autonomy tier: supervised"
        ])
    }

    // MARK: - Helpers

    private static let fixtureDirectory: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/WorkflowPatchProposals", isDirectory: true)
    }()

    static func loadReport(named: String) throws -> HarnWorkflowPatchValidationReport {
        let json = try WorkflowPatchProposalFixture.load(named: named, from: fixtureDirectory)
        return try JSONDecoder().decode(HarnWorkflowPatchValidationReport.self, from: Data(json.utf8))
    }
}
