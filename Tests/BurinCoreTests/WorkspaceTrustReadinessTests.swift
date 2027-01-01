//
//  WorkspaceTrustReadinessTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class WorkspaceTrustReadinessTests: XCTestCase {
    private var root: URL!
    private var store: WorkspaceTrustStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-trust-readiness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = WorkspaceTrustStore(filePath: root.appendingPathComponent("trust.json").path)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        store = nil
        try super.tearDownWithError()
    }

    func testAnUnknownWorkspaceReportsANonBlockingTrustAdvisory() async throws {
        let outcome = await WorkspaceTrustReadiness(
            projectRoot: root.path,
            store: store
        ).evaluate()

        let concern = try XCTUnwrap(outcome.advisory)
        XCTAssertEqual(concern.cause, .workspaceTrustNotGranted)
        XCTAssertEqual(
            concern.summary,
            "This folder is read-only. Until you trust it, Burin can read and search it, but doesn't map the project, run anything from it or take instructions from it. Its .env, model settings and skills are not used."
        )
        XCTAssertTrue(concern.remedy.contains("connected services"))
        XCTAssertTrue(concern.remedy.contains("permission rules"))
        XCTAssertFalse(concern.remedy.contains("MCP"))
        XCTAssertTrue(outcome.allowsTurn, "untrusted folders must remain usable for read-only turns")
        XCTAssertNil(outcome.blocker)
        XCTAssertNil(
            store.trustLevel(forProjectRoot: root.path),
            "readiness must not grant trust or persist a decision on the user's behalf"
        )
    }

    func testTheDiagnosticNamesTheSuppressedLayerWithoutExposingTheFolderPath() async throws {
        let outcome = await WorkspaceTrustReadiness(
            projectRoot: root.path,
            store: store
        ).evaluate()

        let diagnostic = try XCTUnwrap(outcome.advisory?.diagnostic)
        XCTAssertTrue(diagnostic.contains("workspace_permission_layer=suppressed"))
        XCTAssertTrue(
            diagnostic.contains(WorkspaceTrustStore.workspaceID(for: root.path)),
            "the trace needs the trust key that selected this record"
        )
        XCTAssertFalse(diagnostic.contains(root.path), "primary paths do not belong in this diagnostic")
    }

    func testTrustingTheWorkspaceClearsTheAdvisoryOnRetry() async {
        let check = WorkspaceTrustReadiness(projectRoot: root.path, store: store)
        _ = await check.evaluate()

        store.setTrustLevel(.trusted, forProjectRoot: root.path)

        let retried = await check.evaluate()
        XCTAssertEqual(retried, .ok)
    }

    func testAnExplicitUntrustedDecisionStillExplainsTheDisabledCapabilities() {
        let outcome = WorkspaceTrustReadiness.assess(
            projectRoot: root.path,
            explicitTrust: .untrusted,
            store: store
        )

        XCTAssertEqual(outcome.advisory?.cause, .workspaceTrustNotGranted)
        XCTAssertTrue(outcome.allowsTurn)
    }

    func testAdvisoriesStayVisibleWithoutMakingTheReportBlocked() {
        let concern = WorkspaceTrustReadiness.untrustedConcern(projectRoot: root.path)
        let report = ReadinessReport(findings: [
            ReadinessFinding(check: .workspaceTrust, outcome: .advisory(concern))
        ])

        XCTAssertEqual(report.advisories.map(\.check), [.workspaceTrust])
        XCTAssertTrue(report.isReady)
        XCTAssertNil(report.blockingMessage)
    }
}
