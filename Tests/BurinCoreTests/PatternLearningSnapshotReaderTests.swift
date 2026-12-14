//
//  PatternLearningSnapshotReaderTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class PatternLearningSnapshotReaderTests: XCTestCase {

    func testProjectsActiveHarnMemoryEvents() throws {
        let fixture = try makeFixture()
        try writeMemoryEvents(
            root: fixture.workspace,
            lines: [
                storeEvent(id: "obs-1", key: "observation:obs-1", value: [
                    "schema": "harn.pattern_learning.v1",
                    "record_kind": "observation",
                    "id": "obs-1",
                    "prompt": "Refactor login tests",
                    "observed_at": "2026-06-27T12:00:00Z"
                ]),
                storeEvent(id: "obs-2", key: "observation:obs-2", value: [
                    "schema": "harn.pattern_learning.v1",
                    "record_kind": "observation",
                    "id": "obs-2",
                    "prompt": "Forgotten prompt",
                    "observed_at": "2026-06-27T12:01:00Z"
                ]),
                storeEvent(id: "foreign", key: "observation:foreign", value: [
                    "schema": "other.schema",
                    "record_kind": "observation",
                    "id": "foreign"
                ]),
                forgetEvent(id: "forget-obs-2", forgottenIDs: ["obs-2"]),
                storeEvent(id: "state", key: "state", value: [
                    "schema": "harn.pattern_learning.v1",
                    "record_kind": "state",
                    "enabled": false,
                    "updated_at": "2026-06-27T12:02:00Z"
                ]),
                storeEvent(id: "pending_prompt", key: "pending:prompt-1", value: [
                    "schema": "harn.pattern_learning.v1",
                    "record_kind": "pending",
                    "kind": "skill",
                    "id": "prompt-1",
                    "source": "prompt_cluster",
                    "name": "learned-login-tests",
                    "title": "Login Tests",
                    "description": "Reusable login test workflow.",
                    "when_to_use": "Use for login test refactors.",
                    "body": "# Login Tests\n",
                    "support": 5,
                    "sample_prompts": ["Refactor login tests"],
                    "tool_sequence": ["look", "edit"],
                    "created_at": "2026-06-27T12:00:00Z",
                    "last_seen_at": "2026-06-27T12:03:00Z"
                ])
            ]
        )

        let reader = try PatternLearningSnapshotReader(projectRoot: fixture.workspace.path)
        let stats = reader.stats()
        XCTAssertFalse(stats.enabled)
        XCTAssertEqual(stats.observationCount, 1)
        XCTAssertEqual(stats.pendingCount, 1)
        XCTAssertEqual(stats.observationCap, 500)
        XCTAssertTrue(stats.skillRoot.hasSuffix("/workspace/.claude/skills"))

        let pending = reader.loadPending()
        XCTAssertEqual(pending.generatedAt, "2026-06-27T12:03:00Z")
        XCTAssertEqual(pending.proposals.map(\.id), ["prompt-1"])
        XCTAssertEqual(pending.proposals.first?.kind, "skill")
        XCTAssertEqual(pending.proposals.first?.whenToUse, "Use for login test refactors.")
    }

    func testTreatsLegacyPendingKindAsSkillProposal() throws {
        let fixture = try makeFixture()
        try writeMemoryEvents(
            root: fixture.workspace,
            lines: [
                storeEvent(id: "pending_prompt", key: "pending:prompt-1", value: [
                    "schema": "harn.pattern_learning.v1",
                    "kind": "pending",
                    "id": "prompt-1",
                    "source": "prompt_cluster",
                    "name": "learned-login-tests",
                    "title": "Login Tests",
                    "support": 5
                ])
            ]
        )

        let pending = try PatternLearningSnapshotReader(projectRoot: fixture.workspace.path).loadPending()
        XCTAssertEqual(pending.proposals.first?.kind, "skill")
    }

    func testMissingMemoryFileDefaultsToEmptyEnabledSnapshot() throws {
        let fixture = try makeFixture()
        let reader = try PatternLearningSnapshotReader(projectRoot: fixture.workspace.path)

        XCTAssertTrue(reader.loadPending().proposals.isEmpty)
        let stats = reader.stats()
        XCTAssertTrue(stats.enabled)
        XCTAssertEqual(stats.observationCount, 0)
        XCTAssertEqual(stats.pendingCount, 0)
    }

    private func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-pattern-learning-reader-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }

    private func writeMemoryEvents(root: URL, lines: [String]) throws {
        let file = root
            .appendingPathComponent(".harn/memory/project/pattern-learning", isDirectory: true)
            .appendingPathComponent("events.jsonl")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }

    private func storeEvent(id: String, key: String, value: [String: Any]) throws -> String {
        try jsonLine([
            "type": "store",
            "id": id,
            "namespace": "project/pattern-learning",
            "key": key,
            "value": value,
            "tags": [],
            "stored_at": "2026-06-27T12:00:00Z"
        ])
    }

    private func forgetEvent(id: String, forgottenIDs: [String]) throws -> String {
        try jsonLine([
            "type": "forget",
            "id": id,
            "namespace": "project/pattern-learning",
            "predicate": [:],
            "forgotten_ids": forgottenIDs,
            "forgotten_at": "2026-06-27T12:02:00Z"
        ])
    }

    private func jsonLine(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return try XCTUnwrap(String(bytes: data, encoding: .utf8))
    }
}
