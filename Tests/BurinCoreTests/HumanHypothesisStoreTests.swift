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

    func testRenderPromptBlockLabelsHypothesesAsPriors() throws {
        let fixture = try makeFixture()
        let store = HumanHypothesisStore()
        _ = try store.create(
            HumanHypothesisDraft(
                title: "Pagination suspicion",
                rawNote: "503s may be collection pagination.",
                author: "oncall",
                scopeKind: .repo,
                scopeValue: "burin-code",
                confidence: .medium,
                suggestedVerificationSteps: ["inspect Honeycomb pagination traces"],
                suggestedTools: ["Honeycomb MCP"]
            ),
            workspaceRoot: fixture.workspace.path
        )

        let block = try store.renderPromptBlock(workspaceRoot: fixture.workspace.path, task: "debug 503s")

        XCTAssertTrue(block.contains("unverified expert priors"))
        XCTAssertTrue(block.contains("Verify before relying"))
        XCTAssertTrue(block.contains("Pagination suspicion"))
        XCTAssertTrue(block.contains("Tools: Honeycomb MCP"))
    }

    func testScopeFilteringIncludesMatchingFileAndExcludesUnrelatedScopedHypotheses() throws {
        let fixture = try makeFixture()
        let store = HumanHypothesisStore()
        _ = try store.create(
            HumanHypothesisDraft(
                title: "Relevant file",
                rawNote: "The parser bug is probably in this file.",
                scopeKind: .file,
                scopeValue: "Sources/Parser.swift"
            ),
            workspaceRoot: fixture.workspace.path
        )
        _ = try store.create(
            HumanHypothesisDraft(
                title: "Other service",
                rawNote: "Billing retries are suspicious.",
                scopeKind: .service,
                scopeValue: "billing"
            ),
            workspaceRoot: fixture.workspace.path
        )

        let relevant = try store.relevantHypotheses(
            workspaceRoot: fixture.workspace.path,
            task: "fix parser",
            activeFilePaths: [fixture.workspace.appendingPathComponent("Sources/Parser.swift").path]
        )

        XCTAssertEqual(relevant.map(\.title), ["Relevant file"])
    }

    func testDueCheckbackHypothesisIsIncludedEvenWhenScopeDoesNotMatchTask() throws {
        let fixture = try makeFixture()
        let store = HumanHypothesisStore()
        let due = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 1)))
        let now = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 8)))
        _ = try store.create(
            HumanHypothesisDraft(
                title: "Check oncall hunch",
                rawNote: "Revisit the oncall pagination hunch.",
                scopeKind: .service,
                scopeValue: "linear",
                checkbackAt: due
            ),
            workspaceRoot: fixture.workspace.path
        )

        let relevant = try store.relevantHypotheses(
            workspaceRoot: fixture.workspace.path,
            task: "unrelated task",
            now: now
        )

        XCTAssertEqual(relevant.first?.title, "Check oncall hunch")
    }

    func testExpiredHypothesisIsExcludedFromPromptEvenWhenScopeMatches() throws {
        let fixture = try makeFixture()
        let store = HumanHypothesisStore()
        let expiry = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 7)))
        let now = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 8)))
        _ = try store.create(
            HumanHypothesisDraft(
                title: "Expired hunch",
                rawNote: "This repo-wide hunch should no longer be injected.",
                scopeKind: .repo,
                scopeValue: "burin-code",
                expiresAt: expiry
            ),
            workspaceRoot: fixture.workspace.path
        )

        XCTAssertEqual(try store.renderPromptBlock(workspaceRoot: fixture.workspace.path, now: now), "")
    }

    func testStatusUpdateCanAttachEvidenceAndRemoveFromPrompt() throws {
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
        XCTAssertEqual(try store.renderPromptBlock(workspaceRoot: fixture.workspace.path), "")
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
