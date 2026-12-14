//
//  LibrarianStoreClusterThreeTests.swift
//  BurinCoreTests
//
//  Tests for runner-style registry-routed readiness capture.
//

import Foundation
import XCTest
@testable import BurinCore

final class LibrarianStoreClusterThreeTests: XCTestCase {

    // MARK: - AgentPipelineRunner registry-routed readiness capture

    func testRunnerStyleRegistryRoutedReadinessMatchesDirectCapture() async throws {
        // `AgentPipelineRunner.runViaRustVM` builds a core registry via
        // `LibrarianRegistryBuilder.makeCoreRegistry()` and threads it
        // into `ProjectContextReadiness.capture(...)`. Replicate that
        // call shape directly and assert it converges on the same
        // component payload the direct (sync) path produces. If the
        // builder ever stops registering the prompts/hypotheses
        // lanes (or registers them with a divergent default),
        // this test breaks.
        let fixture = try makeFixture()
        let promptStore = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try promptStore.saveLibrary([
            PromptLibrarianFragment(
                id: "cluster-three-runner",
                title: "Runner readiness fragment",
                body: "Routed through LibrarianRegistryBuilder.makeCoreRegistry().",
                provenance: "test-fixture",
                status: "accepted"
            )
        ])
        _ = try HumanHypothesisStore().create(
            HumanHypothesisDraft(
                title: "Runner registry fan-out is read-only",
                rawNote: "AgentPipelineRunner reads readiness, never mutates.",
                author: "test",
                scopeKind: .repo,
                scopeValue: "burin"
            ),
            workspaceRoot: fixture.workspace.path
        )

        let now = Date(timeIntervalSince1970: 9_000)
        let runnerRegistry = await LibrarianRegistryBuilder.makeCoreRegistry()
        let runnerRouted = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: runnerRegistry,
            now: now
        )
        let directReadiness = ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            now: now
        )

        XCTAssertEqual(runnerRouted.components.map(\.id), directReadiness.components.map(\.id))
        XCTAssertEqual(runnerRouted.components.map(\.state), directReadiness.components.map(\.state))
        XCTAssertEqual(
            Set(runnerRouted.traceArtifacts.map(\.id)),
            Set(directReadiness.traceArtifacts.map(\.id))
        )
        XCTAssertEqual(runnerRouted.ready, directReadiness.ready)
        XCTAssertEqual(runnerRouted.gaps, directReadiness.gaps)
        XCTAssertTrue(
            runnerRouted.traceArtifacts.contains { $0.id == "librarian:cluster-three-runner" },
            "Runner-style registry must surface accepted prompt-librarian fragment"
        )
    }

    // MARK: - Fixture

    private struct LibrarianFixture {
        let root: URL
        let home: URL
        let workspace: URL
    }

    private func makeFixture() throws -> LibrarianFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-librarian-cluster-three-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let home = root.appendingPathComponent("home", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return LibrarianFixture(root: root, home: home, workspace: workspace)
    }
}
