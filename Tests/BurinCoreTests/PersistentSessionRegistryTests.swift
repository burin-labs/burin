//
//  PersistentSessionRegistryTests.swift
//  BurinCoreTests
//

import XCTest
import AcceptanceSupport
@testable import BurinCore

final class PersistentSessionRegistryTests: XCTestCase {

    private func tempStore() -> URL {
        guard let dir = try? makeTemporaryDirectory(prefix: "burin-session-registry-tests") else {
            XCTFail("could not create a temporary registry directory")
            return FileManager.default.temporaryDirectory.appendingPathComponent("missing/registry.json")
        }
        return dir.appendingPathComponent("registry.json")
    }

    func testLoadReturnsEmptySnapshotWhenFileMissing() {
        let registry = PersistentSessionRegistry(storeURL: tempStore())
        let snapshot = registry.load()
        XCTAssertTrue(snapshot.records.isEmpty)
    }

    func testSaveSyncWritesAtomically() throws {
        let url = tempStore()
        let registry = PersistentSessionRegistry(storeURL: url)
        let record = PersistentSessionRecord(
            id: UUID().uuidString,
            kind: "agentLoop",
            label: "Agent Loop / scope",
            projectRoot: "/repo",
            task: "describe X",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            state: "running",
            externalSessionID: "sess-abc",
            externalRuntimeBaseURL: "http://127.0.0.1:28900"
        )
        try registry.saveSync([record])

        let reloaded = registry.load()
        XCTAssertEqual(reloaded.records.count, 1)
        XCTAssertEqual(reloaded.records.first?.externalSessionID, "sess-abc")
        XCTAssertEqual(reloaded.records.first?.externalRuntimeBaseURL, "http://127.0.0.1:28900")
        XCTAssertEqual(reloaded.liveCount, 1)
    }

    func testClearRemovesStoreFile() throws {
        let url = tempStore()
        let registry = PersistentSessionRegistry(storeURL: url)
        try registry.saveSync([])
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        registry.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testRehydrateRestoresEntriesIntoInMemoryRegistry() async throws {
        let url = tempStore()
        let registry = PersistentSessionRegistry(storeURL: url)
        let recordA = PersistentSessionRecord(
            id: UUID().uuidString,
            kind: "agentLoop",
            label: "loop-a",
            projectRoot: "/repo-a",
            task: "do A",
            startedAt: Date(),
            state: "running"
        )
        let recordB = PersistentSessionRecord(
            id: UUID().uuidString,
            kind: "notebookCell",
            label: "cell-b",
            projectRoot: "/repo-a",
            startedAt: Date(),
            endedAt: Date(),
            state: "finished"
        )
        try registry.saveSync([recordA, recordB])

        // Use a private throwaway HarnSessionRegistry-style snapshot to
        // avoid leaking state into HarnSessionRegistry.shared across tests.
        let snapshot = registry.load()
        XCTAssertEqual(snapshot.records.count, 2)
        XCTAssertEqual(snapshot.liveCount, 1)

        let rehydratedA = HarnSessionEntry.from(persistent: recordA)
        XCTAssertEqual(rehydratedA?.label, "loop-a")
        XCTAssertEqual(rehydratedA?.kind, .agentLoop)
        XCTAssertEqual(rehydratedA?.state, .running)
    }

    func testRoundTripPreservesExternalAnchorFields() throws {
        let url = tempStore()
        let registry = PersistentSessionRegistry(storeURL: url)
        let id = UUID()
        let entry = HarnSessionEntry(
            id: id,
            kind: .agentLoop,
            label: "scope",
            projectRoot: "/repo",
            pipelinePath: "/repo/.harn/burin-agent.harn",
            task: "do work",
            model: "or-gemini-flash",
            provider: "openrouter",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            state: .running
        )
        let record = entry.toPersistentRecord(
            externalSessionID: "sess-xyz",
            externalRuntimeBaseURL: "http://127.0.0.1:28900"
        )
        try registry.saveSync([record])

        let snapshot = registry.load()
        let restored = HarnSessionEntry.from(persistent: snapshot.records[0])
        XCTAssertEqual(restored?.id, id)
        XCTAssertEqual(restored?.label, "scope")
        XCTAssertEqual(restored?.model, "or-gemini-flash")
        XCTAssertEqual(restored?.kind, .agentLoop)
        XCTAssertEqual(restored?.state, .running)
        XCTAssertEqual(snapshot.records[0].externalSessionID, "sess-xyz")
    }

    func testDiskRoundTripPreservesFailurePresentationAndCompletionTime() throws {
        let url = tempStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let registry = PersistentSessionRegistry(storeURL: url)
        let endedAt = Date(timeIntervalSince1970: 1_700_000_100)
        var entry = HarnSessionEntry(kind: .agentLoop, label: "Recover access", projectRoot: "/repo", state: .failed)
        entry.endedAt = endedAt
        entry.failureReason = "The model provider refused the key."
        entry.failureAcknowledged = true
        try registry.saveSync([entry.toPersistentRecord()])

        let restored = try XCTUnwrap(HarnSessionEntry.from(persistent: registry.load().records[0]))
        XCTAssertEqual(restored.state, .failed)
        XCTAssertEqual(restored.failureReason, entry.failureReason)
        XCTAssertTrue(restored.failureAcknowledged)
        XCTAssertEqual(restored.endedAt, endedAt)
    }
}
