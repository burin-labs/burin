//
//  LibrarianStoreClusterFourTests.swift
//  BurinAppTests
//
//  Tests for App-side librarian registry wiring and routed UI reads.
//

import Foundation
import XCTest
import BurinCore
@testable import BurinApp

private struct LibrarianClusterFourFixture {
    let root: URL
    let home: URL
    let workspace: URL
}

@MainActor
final class LibrarianStoreClusterFourTests: XCTestCase {

    func testMakeAppRegistryRegistersEveryLane() async {
        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        let lanes = await registry.lanes()
        XCTAssertEqual(
            Set(lanes),
            Set(LibrarianLane.allCases),
            "App registry must register every lane including harn_facts"
        )
    }

    func testMakeAppRegistryHarnFactsLaneSurfacesProbeFacts() async throws {
        let fixture = try makeFixture()
        let ledger = fixture.workspace.appendingPathComponent(".harn/memory/project/facts/events.jsonl")
        try FileManager.default.createDirectory(
            at: ledger.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"type":"store","id":"probe_fact_app","value":{"schema":"harn.fact.v1","id":"probe_fact_app","claim":"app registry routes facts","confidence":0.8,"evidence":[],"provenance":{"source":"probe","probe_kind":"typecheck"}},"stored_at":"2026-05-25T01:43:44.284903+00:00"}
        """.write(to: ledger, atomically: true, encoding: .utf8)

        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        let results = await registry.query(
            LibrarianQuery(lane: .harnFacts, projectRoot: fixture.workspace.path)
        )
        XCTAssertEqual(results.count, 1)
        if case let .harnFact(fact) = results[0] {
            XCTAssertEqual(fact.id, "probe_fact_app")
            XCTAssertEqual(fact.probeKind, "typecheck")
        } else {
            XCTFail("expected harn fact, got \(results[0])")
        }
    }

    func testPromptLibrarianWorkbenchModelReloadRoutesLibraryThroughPromptsLane() async throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.saveLibrary([
            PromptLibrarianFragment(
                id: "cluster-four-accepted",
                title: "App registry migration",
                body: "Route UI reads through the App registry.",
                provenance: "test-fixture",
                status: "accepted"
            )
        ])

        // Use an explicit registry override so we don't depend on the
        // default home directory's contents.
        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        let model = PromptLibrarianWorkbenchModel(
            projectRoot: fixture.workspace.path,
            librarianRegistry: registry
        )
        try await model.reload()

        XCTAssertEqual(
            model.library.map(\.id),
            ["cluster-four-accepted"],
            "Reload must surface the accepted library fragment via the prompts lane"
        )
    }

    func testHypothesesInboxViewReadRoutesThroughHypothesesLane() async throws {
        // The view's `.task { await reload() }` ultimately invokes the
        // hypotheses lane on the App-built registry. We exercise that
        // contract through the registry directly here since SwiftUI
        // views aren't readily mountable in unit tests; the lane
        // adapter is the routed contract the view depends on.
        let fixture = try makeFixture()
        _ = try HumanHypothesisStore().create(
            HumanHypothesisDraft(
                title: "App registry surfaces hypothesis",
                rawNote: "UI views route through the App registry.",
                author: "test",
                scopeKind: .repo,
                scopeValue: "burin"
            ),
            workspaceRoot: fixture.workspace.path
        )

        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        let results = await registry.query(
            LibrarianQuery(lane: .hypotheses, projectRoot: fixture.workspace.path)
        )
        XCTAssertEqual(results.count, 1)
        if case let .hypothesis(record) = results[0] {
            XCTAssertEqual(record.title, "App registry surfaces hypothesis")
        } else {
            XCTFail("expected hypothesis, got \(results[0])")
        }
    }

    func testLayeredContextLaneSurfacesAssembledSnapshotForInspector() async throws {
        // `ContextInspectorView.reloadSnapshot()` routes its assembled
        // snapshot through the layered_context lane. Lock that
        // routing here.
        let fixture = try makeFixture()
        let assembled = HarnContextSnapshot(
            assembledAt: Date(timeIntervalSince1970: 9_001),
            projectRoot: fixture.workspace.path,
            systemPrompt: "live prompt",
            layers: [
                HarnContextLayerSnapshot(
                    id: "memories",
                    title: "Memories",
                    tokenCeiling: 1_200,
                    body: "- cluster four sample",
                    estimatedTokens: 5
                )
            ]
        )
        try HarnContextSnapshotStore().write(assembled, workspaceRoot: fixture.workspace.path)

        let registry = await LibrarianRegistryBuilder.makeAppRegistry()
        let results = await registry.query(
            LibrarianQuery(lane: .layeredContext, projectRoot: fixture.workspace.path)
        )
        XCTAssertEqual(results.count, 1)
        if case let .layeredContext(snapshot) = results[0] {
            XCTAssertEqual(snapshot.layers.first?.id, "memories")
        } else {
            XCTFail("expected layered context, got \(results[0])")
        }
    }

    private func makeFixture() throws -> LibrarianClusterFourFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-librarian-cluster-four-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let home = root.appendingPathComponent("home", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return LibrarianClusterFourFixture(root: root, home: home, workspace: workspace)
    }
}
