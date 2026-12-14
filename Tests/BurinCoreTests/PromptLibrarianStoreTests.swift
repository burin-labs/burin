//
//  PromptLibrarianStoreTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class PromptLibrarianStoreTests: XCTestCase {

    func testTenantIDIsStableAndProjectScoped() throws {
        let fixtureA = try makeFixture()
        let fixtureB = try makeFixture()
        let storeA1 = try PromptLibrarianStore(projectRoot: fixtureA.workspace.path)
        let storeA2 = try PromptLibrarianStore(projectRoot: fixtureA.workspace.path)
        let storeB = try PromptLibrarianStore(projectRoot: fixtureB.workspace.path)

        XCTAssertEqual(storeA1.tenantID, storeA2.tenantID)
        XCTAssertNotEqual(storeA1.tenantID, storeB.tenantID)
        XCTAssertTrue(storeA1.tenantID.hasPrefix("burin-"))
    }

    func testHarvestAppendsAndDeduplicatesByID() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        let early = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 4, day: 28)))
        let later = early.addingTimeInterval(3600)

        try store.harvestConversation(.init(
            id: "session-1",
            tenantID: store.tenantID,
            text: "Refactor the rust monorepo build to use sccache",
            capturedAt: early
        ))
        try store.harvestConversation(.init(
            id: "session-2",
            tenantID: store.tenantID,
            text: "Refactor the rust monorepo build to share nextest config",
            capturedAt: early
        ))
        // Second capture for session-1 must overwrite, not append a duplicate.
        try store.harvestConversation(.init(
            id: "session-1",
            tenantID: store.tenantID,
            text: "Refactor the rust monorepo build (resumed)",
            capturedAt: later
        ))

        let records = store.loadHarvestedConversations()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.first(where: { $0.id == "session-1" })?.text, "Refactor the rust monorepo build (resumed)")
    }

    func testHarvestRespectsTranscriptCap() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        let cap = PromptLibrarianStore.transcriptCap
        for i in 0..<(cap + 5) {
            try store.harvestConversation(.init(
                id: "session-\(i)",
                tenantID: store.tenantID,
                text: "request number \(i)"
            ))
        }
        let records = store.loadHarvestedConversations()
        XCTAssertEqual(records.count, cap)
        XCTAssertEqual(records.first?.id, "session-5", "oldest entries should be dropped FIFO")
        XCTAssertEqual(records.last?.id, "session-\(cap + 4)")
    }

    func testAcceptProposalPromotesIntoCatalogAndDropsFromPending() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        let proposal = PromptLibrarianFragment(
            id: "kmeans-test",
            title: "Hotspot",
            body: "Canonical prefix.",
            provenance: "kmeans",
            status: "pending_review"
        )
        try store.replacePending([proposal])
        let accepted = try store.acceptProposal(id: "kmeans-test")
        XCTAssertEqual(accepted.status, "accepted")
        XCTAssertTrue(store.loadPending().proposals.isEmpty)
        XCTAssertEqual(store.loadLibrary().map(\.id), ["kmeans-test"])

        XCTAssertThrowsError(try store.acceptProposal(id: "kmeans-test")) { error in
            guard let err = error as? PromptLibrarianStoreError,
                  case .proposalNotFound = err else {
                XCTFail("expected proposalNotFound, got \(error)")
                return
            }
        }
    }

    func testRejectRemovesProposalWithoutTouchingCatalog() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.replacePending([
            PromptLibrarianFragment(id: "kmeans-a", title: "A", body: "A", provenance: "kmeans", status: "pending_review"),
            PromptLibrarianFragment(id: "kmeans-b", title: "B", body: "B", provenance: "kmeans", status: "pending_review")
        ])
        try store.rejectProposal(id: "kmeans-a")
        let pending = store.loadPending()
        XCTAssertEqual(pending.proposals.map(\.id), ["kmeans-b"])
        XCTAssertTrue(store.loadLibrary().isEmpty)
    }

    func testLoadStateReadsHarnWrittenInjectionTelemetry() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        let stateURL = URL(fileURLWithPath: store.directoryPath, isDirectory: true)
            .appendingPathComponent("burin.agent_context.prompt_librarian.state.jsonl")
        try FileManager.default.createDirectory(
            at: stateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let line = [
            #"{"event_id":1,"session_id":"burin.agent_context.prompt_librarian.state","#,
            #""kind":{"kind":"custom","type":"LibrarianEntry"},"payload":{"operation":"replace","value":{"#,
            #""utility":{"rust-tests":{"injectionCount":2,"overrideCount":1,"#,
            #""lastInjectedAt":"2026-06-27T20:08:05.492Z","score":0.75}},"#,
            #""optedOut":["old-fragment"],"sessionFragments":{"session-1":"rust-tests"}}},"#,
            #""tags":["agent_context","prompt_librarian","state"],"headers":{},"#,
            #""ts_ms":1782581285492,"ts":"2026-06-27T20:08:05.492Z","record_hash":"sha256:test"}"#
        ].joined()
        try (line + "\n").write(to: stateURL, atomically: true, encoding: .utf8)

        let state = store.loadState()
        let utility = try XCTUnwrap(state.utility["rust-tests"])
        XCTAssertEqual(utility.injectionCount, 2)
        XCTAssertEqual(utility.overrideCount, 1)
        XCTAssertEqual(utility.score, 0.75)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let injectedAt = try XCTUnwrap(utility.lastInjectedAt)
        let expectedInjectedAt = try XCTUnwrap(formatter.date(from: "2026-06-27T20:08:05.492Z"))
        XCTAssertEqual(injectedAt.timeIntervalSince1970, expectedInjectedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(state.optedOut, ["old-fragment"])
        XCTAssertEqual(state.sessionFragments["session-1"], "rust-tests")
    }

    func testRecordOverrideDecaysScoreAndEvictionDropsBelowFloor() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        let fragment = PromptLibrarianFragment(id: "decayable", title: "decayable", body: "context", status: "accepted")
        try store.saveLibrary([fragment])
        // recordOverride starts from the default utility score of 1.0.
        // Four overrides in a row: 1.0 → 0.5 → 0.25 → 0.125 → 0.0625 (well below the 0.1 floor).
        for _ in 0..<4 {
            _ = try store.recordOverride(fragmentID: "decayable")
        }
        let evicted = try store.evictBelowFloor()
        XCTAssertEqual(evicted, ["decayable"])
        XCTAssertTrue(store.loadLibrary().isEmpty)
    }

    func testExportProducesJSONLPerFragment() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.saveLibrary([
            PromptLibrarianFragment(id: "a", title: "A", body: "alpha"),
            PromptLibrarianFragment(id: "b", title: "B", body: "beta")
        ])
        let jsonl = try store.exportLibraryAsJSONL()
        let lines = jsonl.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("\"id\":\"a\""))
        XCTAssertTrue(lines[1].contains("\"id\":\"b\""))
    }

    func testWipeRemovesPerRepoState() throws {
        let fixture = try makeFixture()
        let store = try PromptLibrarianStore(projectRoot: fixture.workspace.path)
        try store.harvestConversation(.init(id: "s1", tenantID: store.tenantID, text: "hi"))
        try store.saveLibrary([PromptLibrarianFragment(id: "f1", title: "F1", body: "x")])
        try store.replacePending([PromptLibrarianFragment(id: "f2", title: "F2", body: "y", status: "pending_review")])

        try store.wipeAll()

        XCTAssertTrue(store.loadHarvestedConversations().isEmpty)
        XCTAssertTrue(store.loadLibrary().isEmpty)
        XCTAssertTrue(store.loadPending().proposals.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.libraryPath))
    }

    private func makeFixture() throws -> (root: URL, workspace: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "burin-prompt-librarian-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, workspace)
    }
}
