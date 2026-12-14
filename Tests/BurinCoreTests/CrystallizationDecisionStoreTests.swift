import XCTest
@testable import BurinCore

/// Tests for the local accept/reject/snooze ledger added in issue #276.
/// The ledger lives in `<projectRoot>/.burin/crystallization/decisions.json`
/// and survives process restarts.
final class CrystallizationDecisionStoreTests: XCTestCase {

    func testAcceptingPersistsToDisk() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("decisions.json")

        let store = try CrystallizationDecisionStore(storagePath: path)
        try store.accept(id: "candidate-1", kind: .workflow, destinationPath: "/tmp/out.harn")

        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        // Round-trip through a fresh instance to confirm persistence.
        let reloaded = try CrystallizationDecisionStore(storagePath: path)
        XCTAssertEqual(reloaded.allDecisions.count, 1)
        XCTAssertEqual(reloaded.decision(forID: "candidate-1", kind: .workflow)?.id, "candidate-1")
        XCTAssertTrue(reloaded.isHidden(id: "candidate-1", kind: .workflow))
    }

    func testRejectAndClear() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("decisions.json")

        let store = try CrystallizationDecisionStore(storagePath: path)
        try store.reject(id: "candidate-2", kind: .contextPack, reason: "unsafe side effect")
        XCTAssertTrue(store.isHidden(id: "candidate-2", kind: .contextPack))

        try store.clear(id: "candidate-2", kind: .contextPack)
        XCTAssertNil(store.decision(forID: "candidate-2", kind: .contextPack))
        XCTAssertFalse(store.isHidden(id: "candidate-2", kind: .contextPack))
    }

    func testSnoozeHidesUntilExpiry() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("decisions.json")

        let store = try CrystallizationDecisionStore(storagePath: path)
        let future = Date().addingTimeInterval(60 * 60 * 24)
        try store.snooze(id: "candidate-3", kind: .workflow, until: future)
        XCTAssertTrue(store.isHidden(id: "candidate-3", kind: .workflow))

        // Time-travel past the snooze: should no longer be hidden.
        XCTAssertFalse(store.isHidden(
            id: "candidate-3",
            kind: .workflow,
            now: future.addingTimeInterval(60)
        ))
    }

    func testRecordingTwiceReplacesPreviousDecision() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("decisions.json")

        let store = try CrystallizationDecisionStore(storagePath: path)
        try store.snooze(id: "candidate-4", kind: .workflow, until: Date().addingTimeInterval(60))
        try store.accept(id: "candidate-4", kind: .workflow, destinationPath: nil)

        XCTAssertEqual(store.allDecisions.count, 1)
        if case .accepted = store.decision(forID: "candidate-4", kind: .workflow)?.decision {
            // expected
        } else {
            XCTFail("expected accepted")
        }
    }

    func testRejectsUnknownSchema() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("decisions.json")

        let bad = #"{"schema":"evil","schema_version":1,"entries":[]}"#
        try bad.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try CrystallizationDecisionStore(storagePath: path)) { error in
            if case CrystallizationDecisionStoreError.unknownSchema = error { return }
            XCTFail("expected unknownSchema, got \(error)")
        }
    }

    func testRejectsFutureSchemaVersion() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("decisions.json")

        let bad = #"{"schema":"burin.crystallization.decisions","schema_version":99,"entries":[]}"#
        try bad.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try CrystallizationDecisionStore(storagePath: path)) { error in
            if case CrystallizationDecisionStoreError.unsupportedSchemaVersion = error { return }
            XCTFail("expected unsupportedSchemaVersion, got \(error)")
        }
    }

    private func makeTempDir() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("decision-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }
}
