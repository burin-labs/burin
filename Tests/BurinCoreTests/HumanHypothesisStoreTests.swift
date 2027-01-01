//
//  HumanHypothesisStoreTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class HumanHypothesisStoreTests: XCTestCase {
    func testEmptyWorkspaceRootIsRejected() {
        let store = HumanHypothesisStore()

        XCTAssertThrowsError(try store.hypothesesRoot(workspaceRoot: "  ")) { error in
            XCTAssertEqual(error as? HumanHypothesisStoreError, .emptyWorkspaceRoot)
        }
    }

    func testCreateWritesScopedHypothesisAndNormalizesFormLists() throws {
        let fixture = try makeFixture()
        let store = HumanHypothesisStore()
        let now = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 8)))

        let record = try store.create(
            HumanHypothesisDraft(
                title: "",
                rawNote: "  I think 503s are pagination again.\nCheck Honeycomb first. ",
                author: "riley",
                scopeKind: .repo,
                scopeValue: "burin-labs/harn",
                scopeTags: [" oncall ", "oncall", ""],
                confidence: .high,
                suggestedVerificationSteps: ["query pagination retries", " query pagination retries "],
                suggestedTools: ["Honeycomb MCP", ""],
                privacyClassification: .confidential
            ),
            workspaceRoot: fixture.workspace.path,
            now: now
        )

        XCTAssertEqual(record.title, "I think 503s are pagination again. Check Honeycomb first.")
        XCTAssertEqual(record.rawNote, "I think 503s are pagination again. Check Honeycomb first.")
        XCTAssertEqual(record.scopeTags, ["oncall"])
        XCTAssertEqual(record.suggestedVerificationSteps, ["query pagination retries"])
        typealias Mutation = AgentContextCollectionMutation<HumanHypothesisRecord>
        let projectionLog = AgentContextProjectionLog<Mutation>(
            root: fixture.workspace,
            sessionID: "burin.agent_context.hypotheses",
            kind: .hypothesis
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: projectionLog.eventsFileURL.path))
    }

    func testStatusUpdateCanAttachEvidence() throws {
        let fixture = try makeFixture()
        let store = HumanHypothesisStore()
        let record = try store.create(
            HumanHypothesisDraft(
                title: "Pagination suspicion",
                rawNote: "503s may be pagination.",
                scopeKind: .repo,
                scopeValue: "repo"
            ),
            workspaceRoot: fixture.workspace.path
        )

        let updated = try store.setStatus(
            id: record.id,
            status: .confirmed,
            workspaceRoot: fixture.workspace.path,
            evidence: HumanHypothesisEvidence(outcome: .confirmed, summary: "Honeycomb trace showed pagination retries.")
        )

        XCTAssertEqual(updated.status, .confirmed)
        XCTAssertEqual(updated.evidence.first?.summary, "Honeycomb trace showed pagination retries.")
    }

    private func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-human-hypothesis-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }
}
