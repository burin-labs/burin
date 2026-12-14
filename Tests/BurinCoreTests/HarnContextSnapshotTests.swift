import Foundation
import XCTest
@testable import BurinCore

final class HarnContextSnapshotTests: XCTestCase {
    func testStoreRoundTripsHarnOwnedSnapshot() throws {
        let workspace = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("harn-context-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let snapshot = HarnContextSnapshot(
            assembledAt: Date(timeIntervalSince1970: 42),
            projectRoot: workspace.path,
            systemPrompt: "system body",
            layers: [
                HarnContextLayerSnapshot(
                    id: "memories",
                    title: "Memories",
                    tokenCeiling: 1_200,
                    body: "Remember the contract.",
                    estimatedTokens: 5
                )
            ]
        )

        let store = HarnContextSnapshotStore()
        try store.write(snapshot, workspaceRoot: workspace.path)

        XCTAssertEqual(store.read(workspaceRoot: workspace.path), snapshot)
    }

    func testMalformedLayerRejectsWholeCheckpoint() {
        let event = HarnAgentEventParams(.object([
            "sessionId": .string("session-1"),
            "kind": .string("typed_checkpoint"),
            "checkpoint": .object([
                "schema": .string(HarnContextSnapshot.schemaIdentifier),
                "assembled_at": .string("2026-07-15T12:34:56Z"),
                "project_root": .string("/tmp/project"),
                "system_prompt": .string("prompt"),
                "layers": .array([.object(["id": .string("missing-fields")])])
            ])
        ]))

        XCTAssertNotNil(event)
        XCTAssertNil(event?.contextSnapshot)
    }

    func testGuidanceResolutionRetainsOrderedScopesAndOmissions() throws {
        let event = try XCTUnwrap(HarnAgentEventParams(.object([
            "kind": .string("typed_checkpoint"),
            "sessionId": .string("session-1"),
            "checkpoint": .object([
                "schema": .string("burin.context_assembly_receipt.v1"),
                "guidance_files_found": .int(3),
                "guidance_files": .array([
                    .object([
                        "path": .string("/home/test/.claude/CLAUDE.md"),
                        "scope": .string("user"),
                        "delivered": .bool(true),
                        "truncated": .bool(true)
                    ]),
                    .object([
                        "path": .string("AGENTS.md"),
                        "scope": .string("workspace"),
                        "delivered": .bool(true),
                        "truncated": .bool(false)
                    ]),
                    .object([
                        "path": .string("packages/a/AGENTS.md"),
                        "scope": .string("scoped"),
                        "delivered": .bool(false),
                        "truncated": .bool(false)
                    ])
                ])
            ])
        ])))
        let resolution = try XCTUnwrap(event.guidanceResolution)
        XCTAssertEqual(resolution.loaded, 2)
        XCTAssertEqual(resolution.omitted, 1)
        XCTAssertEqual(resolution.files.map(\.path), [
            "/home/test/.claude/CLAUDE.md", "AGENTS.md", "packages/a/AGENTS.md"
        ])
        XCTAssertEqual(resolution.files.map(\.scope), ["user", "workspace", "scoped"])
        XCTAssertFalse(resolution.files[2].delivered)
    }
}
