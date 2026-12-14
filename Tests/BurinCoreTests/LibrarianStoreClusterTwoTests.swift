//
//  LibrarianStoreClusterTwoTests.swift
//  BurinCoreTests
//
//  Tests for registry-routed readiness and layered-context consumers.
//

import Foundation
import XCTest
@testable import BurinCore

private struct LibrarianTestFixture {
    let root: URL
    let home: URL
    let workspace: URL
}

final class LibrarianStoreClusterTwoTests: XCTestCase {

    // MARK: - ProjectContextReadiness async/registry-routed capture

    func testMemoriesComponentReadsNotCheckedUntilACallerLoadsThem() async throws {
        // A turn-start capture never runs the memory pipeline. It must say
        // "not checked", not report an empty store as a measured zero.
        let fixture = try makeFixture()
        let registry = await LibrarianRegistryBuilder.makeCoreRegistry()
        let unchecked = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: registry
        )
        XCTAssertEqual(unchecked.components.first { $0.id == "memories" }?.state, "not_checked")

        let memory = try JSONDecoder().decode(ProjectMemory.self, from: Data("""
        {"id": "learned-command-test", "scope": "project", "text": "Run tests with pytest.",
         "status": "accepted", "trust": "observed", "source": "agent_proposed"}
        """.utf8))
        let loaded = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: registry,
            memories: ProjectMemoryListing(memories: [memory])
        )
        let component = loaded.components.first { $0.id == "memories" }
        XCTAssertEqual(component?.state, "ready")
        XCTAssertEqual(component?.count, 1)
        XCTAssertTrue(loaded.traceArtifacts.contains { $0.id == "memory:learned-command-test" })

        // A store the list could not read is not reported as ready.
        let partial = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: registry,
            memories: ProjectMemoryListing(
                memories: [memory], unavailableScopes: [.user], unavailableReason: "user store unreadable"
            )
        )
        let partialComponent = partial.components.first { $0.id == "memories" }
        XCTAssertEqual(partialComponent?.state, "unavailable")
        XCTAssertEqual(partialComponent?.gaps.first, "user store unreadable")
    }

    func testAsyncCaptureRoutesPromptsAndHypothesesThroughLibrarianRegistry() async throws {
        let fixture = try makeFixture()

        // Seed the prompt library with one accepted + one pending fragment.
        // The librarian-fragments component only ever surfaces the accepted
        // fragments through the registry; pending stays on the concrete
        // store (no lane equivalent), so the artifact list must still
        // reflect that the registry-routed fragment is the only one shown.
        let promptStore = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try promptStore.saveLibrary([
            PromptLibrarianFragment(
                id: "cluster-two-accepted",
                title: "Registry-routed house style",
                body: "Route reads through the librarian registry.",
                provenance: "test-fixture",
                status: "accepted"
            )
        ])

        // Seed an active hypothesis; the cluster-two routed reader pulls
        // its records via `LibrarianQuery(lane: .hypotheses, ...)`.
        _ = try HumanHypothesisStore().create(
            HumanHypothesisDraft(
                title: "Read-only fan-out is safe",
                rawNote: "Registry query never mutates underlying stores.",
                author: "test",
                scopeKind: .repo,
                scopeValue: "burin"
            ),
            workspaceRoot: fixture.workspace.path
        )

        let registry = await LibrarianRegistryBuilder.makeCoreRegistry()
        let readiness = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: registry
        )

        XCTAssertTrue(
            readiness.traceArtifacts.contains { $0.id == "librarian:cluster-two-accepted" },
            "Accepted prompt fragment must surface through the registry-routed lane"
        )
        let hypothesisArtifact = readiness.traceArtifacts.first { $0.id.hasPrefix("hypothesis:") }
        XCTAssertNotNil(
            hypothesisArtifact,
            "Hypothesis artifact must surface through the registry-routed lane"
        )

        let hypothesisComponent = readiness.components.first { $0.id == "human_hypotheses" }
        XCTAssertEqual(hypothesisComponent?.state, "ready")
        XCTAssertEqual(hypothesisComponent?.count, 1)
    }

    func testAsyncCaptureWithNilRegistryFallsBackToDirectStores() async throws {
        // The async overload accepts an optional registry. When callers
        // pass nil it must still produce a readiness snapshot — verifying
        // we didn't accidentally hard-require the registry for the
        // existing parity contract.
        let fixture = try makeFixture()

        let readiness = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: nil
        )

        // With no registry the fallback reads the concrete stores; assert
        // only the standard component set.
        XCTAssertEqual(readiness.projectRoot, (fixture.workspace.path as NSString).standardizingPath)
        XCTAssertTrue(readiness.components.contains { $0.id == "memories" })
        XCTAssertTrue(readiness.components.contains { $0.id == "prompt_librarian" })
        XCTAssertTrue(readiness.components.contains { $0.id == "human_hypotheses" })
    }

    func testAsyncCaptureFallsBackPerMissingLane() async throws {
        let fixture = try makeFixture()
        _ = try HumanHypothesisStore().create(
            HumanHypothesisDraft(
                title: "Partial registry still reports hypotheses",
                rawNote: "A registry missing the hypotheses lane should not hide on-disk records.",
                author: "test",
                scopeKind: .repo,
                scopeValue: "burin"
            ),
            workspaceRoot: fixture.workspace.path
        )

        let registry = LibrarianRegistry()
        await registry.register(PromptLibrarianLane())

        let readiness = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: registry
        )

        let hypothesisComponent = readiness.components.first { $0.id == "human_hypotheses" }
        XCTAssertEqual(hypothesisComponent?.state, "ready")
        XCTAssertEqual(hypothesisComponent?.count, 1)
    }

    func testSyncAndAsyncCaptureProduceIdenticalComponentShapeForSameFixture() async throws {
        // Parity guard: both capture overloads must yield identical
        // component ids, states, and artifact ids for the same on-disk
        // fixture. This is the cross-surface contract that the existing
        // `ContextReadinessCrossSurfaceTests` enforces for the IDE/TUI/
        // headless host paths — the new async overload must obey it too.
        let fixture = try makeFixture()
        let registry = await LibrarianRegistryBuilder.makeCoreRegistry()

        let now = Date(timeIntervalSince1970: 7_000)
        let asyncReadiness = await ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            librarianRegistry: registry,
            now: now
        )
        let syncReadiness = ProjectContextReadiness.capture(
            projectRoot: fixture.workspace.path,
            now: now
        )

        XCTAssertEqual(
            asyncReadiness.components.map(\.id),
            syncReadiness.components.map(\.id),
            "Component ids must match between sync and async capture"
        )
        XCTAssertEqual(
            asyncReadiness.components.map(\.state),
            syncReadiness.components.map(\.state),
            "Component states must match between sync and async capture"
        )
        XCTAssertEqual(
            Set(asyncReadiness.traceArtifacts.map(\.id)),
            Set(syncReadiness.traceArtifacts.map(\.id)),
            "Surfaced artifact ids must match between sync and async capture"
        )
        XCTAssertEqual(asyncReadiness.ready, syncReadiness.ready)
        XCTAssertEqual(asyncReadiness.gaps, syncReadiness.gaps)
    }

    // MARK: - LibrarianRegistry layered-context lane

    func testLayeredContextLaneSurfacesAssembledSnapshotForLastSnapshotConsumers() async throws {
        // The last-snapshot host handler depends on this lane returning an
        // already-written assembled snapshot unchanged.
        let fixture = try makeFixture()
        let assembledAt = Date(timeIntervalSince1970: 4_242)
        let assembled = HarnContextSnapshot(
            assembledAt: assembledAt,
            projectRoot: fixture.workspace.path,
            systemPrompt: "live prompt",
            layers: [
                HarnContextLayerSnapshot(
                    id: "memories",
                    title: "Memories",
                    tokenCeiling: 1_200,
                    body: "- example memory",
                    estimatedTokens: 5
                )
            ]
        )
        try HarnContextSnapshotStore().write(assembled, workspaceRoot: fixture.workspace.path)

        let registry = await LibrarianRegistryBuilder.makeCoreRegistry()

        let results = await registry.query(
            LibrarianQuery(lane: .layeredContext, projectRoot: fixture.workspace.path)
        )

        XCTAssertEqual(results.count, 1)
        guard case let .layeredContext(snapshot) = results[0] else {
            return XCTFail("expected layered context, got \(results[0])")
        }
        XCTAssertEqual(snapshot.assembledAt, assembledAt)
        XCTAssertEqual(snapshot.layers.first?.id, "memories")

        // Empty workspace_root must short-circuit at the registry
        // boundary without ever reaching the lane adapter.
        let emptyResults = await registry.query(
            LibrarianQuery(lane: .layeredContext, projectRoot: "")
        )
        XCTAssertTrue(emptyResults.isEmpty)
    }

    // MARK: - Fixture

    private func makeFixture() throws -> LibrarianTestFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-librarian-cluster-two-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let home = root.appendingPathComponent("home", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return LibrarianTestFixture(root: root, home: home, workspace: workspace)
    }
}
