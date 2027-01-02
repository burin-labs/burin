import Foundation
import XCTest
import AcceptanceSupport
@testable import BurinCore

final class BurinWorkflowProposalDriverTests: XCTestCase {
    func testManifestRoundTrip() throws {
        let manifest = BurinWorkflowProposalManifest(
            id: "pr-monitor-verifier-001",
            title: "Insert deterministic verifier",
            summary: "Adds repair branch on verify_fail.",
            baseBundlePath: ".burin/workflows/pr-monitor.bundle.json",
            parentCeilingPath: BurinWorkflowProposalManifest.parentCeilingFile,
            verificationCommands: ["make test"],
            author: BurinWorkflowProposalAuthor(agent: "merge-captain", sessionId: "sess-1", model: "opus-4-7"),
            createdAt: "2026-05-10T17:00:00Z"
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)

        let decoded = try JSONDecoder().decode(BurinWorkflowProposalManifest.self, from: data)
        XCTAssertEqual(decoded, manifest)
        XCTAssertEqual(decoded.schemaVersion, 1)
    }

    func testImporterReadsProposalDirectory() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let record = try BurinWorkflowProposalImporter.read(
            directory: scratch.proposalDirectory.path,
            projectRoot: scratch.root.path
        )

        XCTAssertEqual(record.manifest.id, "pr-monitor-verifier-001")
        XCTAssertEqual(record.resolvedBundlePath, scratch.bundleFile.standardizedFileURL.path)
        XCTAssertEqual(record.resolvedPatchPath, scratch.patchFile.standardizedFileURL.path)
        XCTAssertEqual(record.resolvedParentCeilingPath, scratch.parentFile.standardizedFileURL.path)
    }

    func testImporterReportsMissingBundle() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        try FileManager.default.removeItem(at: scratch.bundleFile)
        XCTAssertThrowsError(try BurinWorkflowProposalImporter.read(
            directory: scratch.proposalDirectory.path,
            projectRoot: scratch.root.path
        )) { error in
            guard case BurinWorkflowProposalImporter.ImportError.bundleMissing = error else {
                XCTFail("Expected bundleMissing, got \(error)")
                return
            }
        }
    }

    func testInventorySurfacesProposalEntries() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let entries = HarnWorkflowPackageInventory.discover(projectRoot: scratch.root.path)
        let proposal = try XCTUnwrap(entries.first(where: { $0.kind == .proposal }))
        XCTAssertEqual(proposal.path, scratch.proposalDirectory.standardizedFileURL.path)
        XCTAssertEqual(proposal.displayName, "Insert deterministic verifier")
        XCTAssertNotNil(proposal.summary)
        XCTAssertTrue(proposal.summary!.contains("proposal pr-monitor-verifier-001"))
    }

    func testInspectReturnsPreviewReport() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let record = try BurinWorkflowProposalImporter.read(
            directory: scratch.proposalDirectory.path,
            projectRoot: scratch.root.path
        )

        let fixture = try Self.loadFixture("pr-monitor-verifier.validation")
        let runner = HarnWorkflowPatchRunner { _ in
            HarnWorkflowPreviewRunner.LaunchOutcome(exitCode: 0, stdout: Self.envelope(fixture), stderr: "")
        }
        let driver = BurinWorkflowProposalDriver(runner: runner)

        // Drop a fake harn binary so findHarnBinary succeeds even
        // though the launcher never invokes it.
        let fakeHarn = scratch.root.appendingPathComponent("harn")
        try Data().write(to: fakeHarn)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHarn.path)

        let report = try driver.inspect(
            record: record,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )
        XCTAssertEqual(report.bundleId, "pr-monitor")
        XCTAssertTrue(report.valid)
    }

    func testApplyRefusesWhenWideningDetected() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let record = try BurinWorkflowProposalImporter.read(
            directory: scratch.proposalDirectory.path,
            projectRoot: scratch.root.path
        )
        let fixture = try Self.loadFixture("pr-monitor-verifier.ceiling-violation")
        // The launcher is invoked but should NOT need to write an
        // output bundle: the driver fails before that point. We still
        // wire the file write so the runner's "missing output" guard
        // doesn't fire on a no-widening fallback.
        let outputBundle = scratch.root.appendingPathComponent("applied.bundle.json")
        let runner = HarnWorkflowPatchRunner { _ in
            try? Data("{}".utf8).write(to: outputBundle)
            return HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 1,
                stdout: Self.envelope(fixture),
                stderr: ""
            )
        }
        let driver = BurinWorkflowProposalDriver(runner: runner)

        let fakeHarn = scratch.root.appendingPathComponent("harn")
        try Data().write(to: fakeHarn)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHarn.path)

        XCTAssertThrowsError(try driver.apply(
            record: record,
            outputBundlePath: outputBundle.lastPathComponent,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )) { error in
            guard case BurinWorkflowProposalDriverError.patchRejectedDueToWidening = error else {
                XCTFail("Expected patchRejectedDueToWidening, got \(error)")
                return
            }
        }

        let appliedDirectory = scratch.proposalDirectory
            .appendingPathComponent(BurinWorkflowProposalManifest.appliedDir)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: appliedDirectory.path),
            "No receipt should be persisted for a refused apply"
        )
    }

    func testApplyRefusesWhenApplyErrorsPresent() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let record = try BurinWorkflowProposalImporter.read(
            directory: scratch.proposalDirectory.path,
            projectRoot: scratch.root.path
        )
        let fixture = try Self.loadFixture("pr-monitor-duplicate.validation")
        let runner = HarnWorkflowPatchRunner { _ in
            HarnWorkflowPreviewRunner.LaunchOutcome(exitCode: 1, stdout: Self.envelope(fixture), stderr: "")
        }
        let driver = BurinWorkflowProposalDriver(runner: runner)

        let fakeHarn = scratch.root.appendingPathComponent("harn")
        try Data().write(to: fakeHarn)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHarn.path)

        XCTAssertThrowsError(try driver.apply(
            record: record,
            outputBundlePath: "applied.bundle.json",
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false)
        )) { error in
            guard case BurinWorkflowProposalDriverError.patchRejectedDueToApplyErrors = error else {
                XCTFail("Expected patchRejectedDueToApplyErrors, got \(error)")
                return
            }
        }
    }

    func testApplyPersistsReceiptOnSuccess() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let record = try BurinWorkflowProposalImporter.read(
            directory: scratch.proposalDirectory.path,
            projectRoot: scratch.root.path
        )

        let fixture = try Self.loadFixture("pr-monitor-verifier.validation")
        let outputURL = scratch.root.appendingPathComponent("applied.bundle.json")
        let runner = HarnWorkflowPatchRunner { _ in
            try? Data("{}".utf8).write(to: outputURL)
            return HarnWorkflowPreviewRunner.LaunchOutcome(
                exitCode: 0,
                stdout: Self.envelope(fixture),
                stderr: ""
            )
        }
        let frozen = Date(timeIntervalSince1970: 1_715_300_000)
        let driver = BurinWorkflowProposalDriver(runner: runner) { frozen }

        let fakeHarn = scratch.root.appendingPathComponent("harn")
        try Data().write(to: fakeHarn)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHarn.path)

        let receipt = try driver.apply(
            record: record,
            outputBundlePath: outputURL.lastPathComponent,
            projectRoot: scratch.root.path,
            config: HarnVMConfig(binaryPath: fakeHarn.path, searchPATH: false),
            reason: "verifier requested"
        )

        XCTAssertEqual(receipt.decision, .applied)
        XCTAssertEqual(receipt.proposalId, "pr-monitor-verifier-001")
        XCTAssertEqual(receipt.bundleId, "pr-monitor")
        XCTAssertEqual(receipt.reason, "verifier requested")
        XCTAssertEqual(receipt.outputBundlePath, outputURL.standardizedFileURL.path)

        let appliedDir = scratch.proposalDirectory
            .appendingPathComponent(BurinWorkflowProposalManifest.appliedDir)
        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: appliedDir.path)
        XCTAssertEqual(savedFiles.count, 1)

        let savedURL = appliedDir.appendingPathComponent(savedFiles[0])
        let savedData = try Data(contentsOf: savedURL)
        let saved = try JSONDecoder().decode(BurinWorkflowProposalReceipt.self, from: savedData)
        XCTAssertEqual(saved, receipt)
    }

    func testRejectPersistsReceipt() throws {
        let scratch = try Self.stagedProposal()
        defer { scratch.cleanup() }

        let record = try BurinWorkflowProposalImporter.read(
            directory: scratch.proposalDirectory.path,
            projectRoot: scratch.root.path
        )

        let driver = BurinWorkflowProposalDriver(runner: HarnWorkflowPatchRunner { _ in
            // Reject does not invoke the runner.
            HarnWorkflowPreviewRunner.LaunchOutcome(exitCode: 0, stdout: "", stderr: "")
        }) { Date(timeIntervalSince1970: 1_715_300_001) }

        let receipt = try driver.reject(
            record: record,
            report: nil,
            reason: "user dismissed"
        )

        XCTAssertEqual(receipt.decision, .rejected)
        XCTAssertEqual(receipt.reason, "user dismissed")
        let rejectedDir = scratch.proposalDirectory
            .appendingPathComponent(BurinWorkflowProposalManifest.rejectedDir)
        let savedFiles = try FileManager.default.contentsOfDirectory(atPath: rejectedDir.path)
        XCTAssertEqual(savedFiles.count, 1)
    }

    // MARK: - Staging helpers

    private struct StagedProposal {
        let root: URL
        let proposalDirectory: URL
        let bundleFile: URL
        let patchFile: URL
        let parentFile: URL

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private static func stagedProposal() throws -> StagedProposal {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("burin-proposal-\(UUID().uuidString)", isDirectory: true)
        let proposalsRoot = root.appendingPathComponent(".burin/workflows/proposals", isDirectory: true)
        let proposalDir = proposalsRoot.appendingPathComponent("pr-monitor-verifier-001", isDirectory: true)
        try FileManager.default.createDirectory(at: proposalDir, withIntermediateDirectories: true)
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: root.path)

        let bundleFile = proposalDir.appendingPathComponent("pr-monitor.bundle.json")
        try Data("{\"id\":\"pr-monitor\"}".utf8).write(to: bundleFile)
        let patchFile = proposalDir.appendingPathComponent(BurinWorkflowProposalManifest.patchFile)
        try Data("{\"schema_version\":1,\"id\":\"pr-monitor-verifier-001\",\"operations\":[]}".utf8)
            .write(to: patchFile)
        let parentFile = proposalDir.appendingPathComponent(BurinWorkflowProposalManifest.parentCeilingFile)
        try Data("""
        {"tools":[],"capabilities":{},"workspace_roots":[],"side_effect_level":"process_exec"}
        """.utf8).write(to: parentFile)

        let manifest = BurinWorkflowProposalManifest(
            id: "pr-monitor-verifier-001",
            title: "Insert deterministic verifier",
            summary: "Adds repair branch on verify_fail.",
            baseBundlePath: bundleFile.lastPathComponent,
            parentCeilingPath: BurinWorkflowProposalManifest.parentCeilingFile,
            verificationCommands: ["make test"],
            author: nil,
            createdAt: "2026-05-10T17:00:00Z"
        )
        let manifestFile = proposalDir.appendingPathComponent(BurinWorkflowProposalManifest.manifestFile)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestFile)

        return StagedProposal(
            root: root,
            proposalDirectory: proposalDir,
            bundleFile: bundleFile,
            patchFile: patchFile,
            parentFile: parentFile
        )
    }

    private static func loadFixture(_ named: String) throws -> String {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/WorkflowPatchProposals", isDirectory: true)
        return try WorkflowPatchProposalFixture.load(named: named, from: directory)
    }

    private static func envelope(_ data: String) -> String {
        """
        {"schemaVersion":1,"ok":true,"data":\(data),"error":null,"warnings":[]}
        """
    }
}
