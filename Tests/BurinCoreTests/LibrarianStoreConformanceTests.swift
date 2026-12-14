//
//  LibrarianStoreConformanceTests.swift
//  BurinCoreTests
//
//  Conformance tests for the BurinCore-side LibrarianStore adapters and the
//  LibrarianRegistry that fans them out.
//

import XCTest
@testable import BurinCore

private struct LibrarianStoreFixture {
    let root: URL
    let home: URL
    let workspace: URL
}

final class LibrarianStoreConformanceTests: XCTestCase {

    // MARK: - Per-lane round-trips

    func testSemanticQueryRejectsBlankTextAndClampsThreshold() throws {
        XCTAssertNil(LibrarianSemanticQuery(text: "  \n "))
        XCTAssertNil(LibrarianSemanticQuery(text: "flight", minimumSimilarity: .infinity))
        XCTAssertEqual(
            try XCTUnwrap(LibrarianSemanticQuery(text: " flight ", minimumSimilarity: 4)).minimumSimilarity,
            1
        )
    }

    func testHypothesesLaneFiltersByStatus() async throws {
        let fixture = try makeFixture()
        let hypothesisStore = HumanHypothesisStore()
        _ = try hypothesisStore.create(
            HumanHypothesisDraft(
                title: "Cache miss after deploy",
                rawNote: "Cache layer is cold after every deploy.",
                author: "kenny",
                scopeKind: .service,
                scopeValue: "api",
                confidence: .medium
            ),
            workspaceRoot: fixture.workspace.path
        )
        let confirmed = try hypothesisStore.create(
            HumanHypothesisDraft(
                title: "Confirmed dead path",
                rawNote: "This branch is dead and proven by traces.",
                author: "kenny",
                scopeKind: .repo,
                scopeValue: "repo:burin"
            ),
            workspaceRoot: fixture.workspace.path
        )
        _ = try hypothesisStore.setStatus(
            id: confirmed.id,
            status: .confirmed,
            workspaceRoot: fixture.workspace.path
        )

        let registry = LibrarianRegistry()
        await registry.register(HumanHypothesisLane())

        let active = await registry.query(
            LibrarianQuery(
                lane: .hypotheses,
                projectRoot: fixture.workspace.path,
                filter: LibrarianFilter(status: "active")
            )
        )
        XCTAssertEqual(active.count, 1)
        guard case let .hypothesis(record) = active[0] else {
            return XCTFail("expected hypothesis, got \(active[0])")
        }
        XCTAssertEqual(record.status, .active)
    }

    func testPromptsLaneReturnsFragmentsFromLibrary() async throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.saveLibrary([
            PromptLibrarianFragment(
                id: "frag-1",
                title: "House style",
                body: "Always prefer plain English.",
                tags: ["style", "tone"],
                status: "accepted",
                score: 0.8
            ),
            PromptLibrarianFragment(
                id: "frag-2",
                title: "Low-score draft",
                body: "Not enough support yet.",
                tags: ["draft"],
                status: "accepted",
                score: 0.2
            )
        ])

        let registry = LibrarianRegistry()
        await registry.register(PromptLibrarianLane())

        // Tag filter narrows to the one tagged fragment.
        let styleOnly = await registry.query(
            LibrarianQuery(
                lane: .prompts,
                projectRoot: fixture.workspace.path,
                filter: LibrarianFilter(tags: ["style"])
            )
        )
        XCTAssertEqual(styleOnly.count, 1)
        guard case let .prompt(fragment) = styleOnly[0] else {
            return XCTFail("expected prompt, got \(styleOnly[0])")
        }
        XCTAssertEqual(fragment.id, "frag-1")

        // minConfidence filter drops the low-scored fragment.
        let highScored = await registry.query(
            LibrarianQuery(
                lane: .prompts,
                projectRoot: fixture.workspace.path,
                filter: LibrarianFilter(minConfidence: 0.5)
            )
        )
        XCTAssertEqual(highScored.count, 1)
        if case let .prompt(fragment) = highScored[0] {
            XCTAssertEqual(fragment.id, "frag-1")
        }
    }

    func testSinceFilterDropsUntimestampedPromptRecords() async throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.saveLibrary([
            PromptLibrarianFragment(
                id: "frag-since",
                title: "Untimestamped fragment",
                body: "Prompt fragments do not carry per-record timestamps.",
                status: "accepted"
            )
        ])

        let registry = LibrarianRegistry()
        await registry.register(PromptLibrarianLane())

        let results = await registry.query(
            LibrarianQuery(
                lane: .prompts,
                projectRoot: fixture.workspace.path,
                filter: LibrarianFilter(since: Date(timeIntervalSince1970: 1))
            )
        )

        XCTAssertTrue(results.isEmpty)
    }

    func testNegativeLimitIsClampedToZero() async throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.saveLibrary([
            PromptLibrarianFragment(id: "frag-limit", title: "Limit", body: "Body")
        ])

        let registry = LibrarianRegistry()
        await registry.register(PromptLibrarianLane())

        let results = await registry.query(
            LibrarianQuery(lane: .prompts, projectRoot: fixture.workspace.path, limit: -1)
        )

        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - Registry-level behaviour

    func testRegistryReturnsRegisteredLanesInCanonicalOrder() async {
        let registry = LibrarianRegistry()
        // Register out of order; lanes() should still come back in
        // LibrarianLane.allCases order.
        await registry.register(LayeredContextLane())
        await registry.register(HumanHypothesisLane())
        await registry.register(PromptLibrarianLane())

        let lanes = await registry.lanes()
        XCTAssertEqual(
            lanes,
            [.prompts, .hypotheses, .layeredContext]
        )
    }

    func testEmptyProjectRootReturnsEmptyResultsAndDoesNotCrash() async throws {
        let registry = LibrarianRegistry()
        await registry.register(HumanHypothesisLane())
        await registry.register(PromptLibrarianLane())
        await registry.register(LayeredContextLane())

        let resultsEmpty = await registry.query(LibrarianQuery(projectRoot: ""))
        XCTAssertTrue(resultsEmpty.isEmpty)

        let resultsBlank = await registry.query(LibrarianQuery(projectRoot: "   "))
        XCTAssertTrue(resultsBlank.isEmpty)

        // Specific lane with an empty root should also stay empty
        // rather than tripping the underlying store's
        // emptyWorkspaceRoot error.
        let perLane = await registry.query(
            LibrarianQuery(lane: .hypotheses, projectRoot: "")
        )
        XCTAssertTrue(perLane.isEmpty)
    }

    func testCrossLaneQueryMergesResults() async throws {
        let fixture = try makeFixture()

        // Seed every lane with one record each so the merge has
        // something to fan in.
        let hypothesisStore = HumanHypothesisStore()
        _ = try hypothesisStore.create(
            HumanHypothesisDraft(
                title: "Hypothesis title",
                rawNote: "Hypothesis body.",
                author: "kenny",
                scopeKind: .repo,
                scopeValue: "burin"
            ),
            workspaceRoot: fixture.workspace.path
        )
        let promptStore = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try promptStore.saveLibrary([
            PromptLibrarianFragment(
                id: "frag-x",
                title: "x",
                body: "Body",
                status: "accepted"
            )
        ])
        let assembled = HarnContextSnapshot(
            assembledAt: Date(),
            projectRoot: fixture.workspace.path,
            systemPrompt: "live prompt",
            layers: []
        )
        try HarnContextSnapshotStore().write(assembled, workspaceRoot: fixture.workspace.path)

        let registry = LibrarianRegistry()
        await registry.register(PromptLibrarianLane())
        await registry.register(HumanHypothesisLane())
        await registry.register(LayeredContextLane())

        let merged = await registry.query(LibrarianQuery(projectRoot: fixture.workspace.path))
        let lanes = merged.map(\.lane)

        // One record per lane, in LibrarianLane.allCases order.
        XCTAssertEqual(lanes, [.prompts, .hypotheses, .layeredContext])
    }

    func testFreshnessReturnsNewestRecordAcrossLanes() async throws {
        let fixture = try makeFixture()

        // The hypothesis is stamped now; the snapshot is far newer.
        let newer = try XCTUnwrap(
            Calendar.current.date(from: DateComponents(year: 2099, month: 5, day: 1))
        )
        _ = try HumanHypothesisStore().create(
            HumanHypothesisDraft(
                title: "Older hypothesis",
                rawNote: "Older record.",
                author: "test",
                scopeKind: .repo,
                scopeValue: "burin"
            ),
            workspaceRoot: fixture.workspace.path
        )

        let assembled = HarnContextSnapshot(
            assembledAt: newer,
            projectRoot: fixture.workspace.path,
            systemPrompt: "live prompt",
            layers: []
        )
        try HarnContextSnapshotStore().write(assembled, workspaceRoot: fixture.workspace.path)

        let registry = LibrarianRegistry()
        await registry.register(HumanHypothesisLane())
        await registry.register(LayeredContextLane())

        let freshness = await registry.freshness(for: fixture.workspace.path)
        XCTAssertEqual(freshness, newer)
    }

    func testFreshnessReturnsNilForEmptyProject() async throws {
        let fixture = try makeFixture()

        let registry = LibrarianRegistry()
        await registry.register(HumanHypothesisLane())
        await registry.register(LayeredContextLane())

        let freshness = await registry.freshness(for: fixture.workspace.path)
        XCTAssertNil(freshness)
    }

    func testRegisteringSameLaneReplacesPrior() async {
        let registry = LibrarianRegistry()
        await registry.register(HumanHypothesisLane())
        await registry.register(HumanHypothesisLane())

        let lanes = await registry.lanes()
        // Still exactly one hypotheses entry.
        XCTAssertEqual(lanes.filter { $0 == .hypotheses }.count, 1)
    }

    // MARK: - Fixture

    private func makeFixture() throws -> LibrarianStoreFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-librarian-store-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let home = root.appendingPathComponent("home", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return LibrarianStoreFixture(root: root, home: home, workspace: workspace)
    }
}
