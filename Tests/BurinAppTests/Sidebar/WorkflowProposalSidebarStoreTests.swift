import BurinCore
import AcceptanceSupport
import Foundation
import XCTest
@testable import BurinApp

@MainActor
final class WorkflowProposalSidebarStoreTests: XCTestCase {
    func testRefreshSurfacesProposalManifestsUnderProjectRoot() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let store = WorkflowProposalSidebarStore()
        store.bind(projectRoot: scratch.root.path)

        XCTAssertEqual(store.proposals.count, 1)
        let summary = try XCTUnwrap(store.proposals.first)
        XCTAssertEqual(summary.id, "pr-monitor-verifier-001")
        XCTAssertEqual(summary.title, "Insert deterministic verifier")
        XCTAssertEqual(summary.directory, scratch.proposalDirectory.standardizedFileURL.path)
    }

    func testLoadReportCachesValidationOutput() async throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let fixture = try Self.loadFixture("pr-monitor-verifier.validation")
        let runner = HarnWorkflowPatchRunner { _ in
            HarnWorkflowPreviewRunner.LaunchOutcome(exitCode: 0, stdout: Self.envelope(fixture), stderr: "")
        }
        // Stage a fake harn binary so the runner's binary lookup
        // succeeds even though the launcher mock never executes it.
        try Data().write(to: scratch.root.appendingPathComponent("harn"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scratch.root.appendingPathComponent("harn").path
        )

        let driver = BurinWorkflowProposalDriver(runner: runner)
        let store = WorkflowProposalSidebarStore(driver: driver, runner: runner)
        store.bind(projectRoot: scratch.root.path)

        let summary = try XCTUnwrap(store.proposals.first)
        await store.loadReport(for: summary)

        let report = try XCTUnwrap(store.reportsByProposalID[summary.id])
        XCTAssertTrue(report.valid)
        XCTAssertEqual(report.bundleId, "pr-monitor")
        XCTAssertNil(store.lastError)
    }

    func testApplyRefuseSurfacesLastError() async throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let fixture = try Self.loadFixture("pr-monitor-verifier.ceiling-violation")
        let runner = HarnWorkflowPatchRunner { _ in
            HarnWorkflowPreviewRunner.LaunchOutcome(exitCode: 1, stdout: Self.envelope(fixture), stderr: "")
        }
        try Data().write(to: scratch.root.appendingPathComponent("harn"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scratch.root.appendingPathComponent("harn").path
        )

        let driver = BurinWorkflowProposalDriver(runner: runner)
        let store = WorkflowProposalSidebarStore(driver: driver, runner: runner)
        store.bind(projectRoot: scratch.root.path)
        let summary = try XCTUnwrap(store.proposals.first)

        let receipt = await store.apply(summary, reason: "smoke")
        XCTAssertNil(receipt)
        XCTAssertNotNil(store.lastError)
        XCTAssertTrue(store.lastError?.contains("Refusing to apply") ?? false)
    }

    // MARK: - Staging helpers

    private struct StagedProposal {
        let root: URL
        let proposalDirectory: URL

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private static func stagedProposal() throws -> StagedProposal {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-proposal-store-\(UUID().uuidString)", isDirectory: true)
        let proposalsRoot = root.appendingPathComponent(".burin/workflows/proposals", isDirectory: true)
        let proposalDir = proposalsRoot.appendingPathComponent("pr-monitor-verifier-001", isDirectory: true)
        try FileManager.default.createDirectory(at: proposalDir, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)

        try Data("{\"id\":\"pr-monitor\"}".utf8)
            .write(to: proposalDir.appendingPathComponent("bundle.json"))
        try Data("{\"schema_version\":1,\"id\":\"pr-monitor-verifier-001\",\"operations\":[]}".utf8)
            .write(to: proposalDir.appendingPathComponent(BurinWorkflowProposalManifest.patchFile))
        try Data("""
        {"tools":[],"capabilities":{},"workspace_roots":[],"side_effect_level":"read_only"}
        """.utf8).write(to: proposalDir.appendingPathComponent(BurinWorkflowProposalManifest.parentCeilingFile))

        let manifest = BurinWorkflowProposalManifest(
            id: "pr-monitor-verifier-001",
            title: "Insert deterministic verifier",
            summary: "Adds repair branch on verify_fail.",
            baseBundlePath: "bundle.json",
            parentCeilingPath: BurinWorkflowProposalManifest.parentCeilingFile,
            verificationCommands: ["make test"],
            author: nil,
            createdAt: "2026-05-10T17:00:00Z"
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(
            to: proposalDir.appendingPathComponent(BurinWorkflowProposalManifest.manifestFile)
        )

        return StagedProposal(root: root, proposalDirectory: proposalDir)
    }

    private static func loadFixture(_ named: String) throws -> String {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("BurinCoreTests/Fixtures/WorkflowPatchProposals", isDirectory: true)
        return try WorkflowPatchProposalFixture.load(named: named, from: directory)
    }

    nonisolated private static func envelope(_ data: String) -> String {
        """
        {"schemaVersion":1,"ok":true,"data":\(data),"error":null,"warnings":[]}
        """
    }
}
