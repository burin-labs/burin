import Foundation
import XCTest
@testable import BurinCore

final class WorkerArtifactTests: XCTestCase {
    func testRunViewArtifactMapsPublicFields() throws {
        let viewArtifact = try decodeViewArtifact(
            """
            {
              "id": "artifact-1",
              "kind": "workspace_file",
              "title": "Foo.swift",
              "preview": "patched file"
            }
            """
        )

        let artifact = viewArtifact.workerArtifact(index: 0)
        XCTAssertEqual(artifact.id, "artifact-1")
        XCTAssertEqual(artifact.kind, "workspace_file")
        XCTAssertEqual(artifact.title, "Foo.swift")
        XCTAssertEqual(artifact.preview, "patched file")
        XCTAssertNil(artifact.path)
        XCTAssertTrue(artifact.filePaths.isEmpty)
        XCTAssertNil(artifact.command)
    }

    func testRunViewArtifactGeneratesStableFallbacks() throws {
        let viewArtifact = try decodeViewArtifact(
            """
            {
              "kind": "agent_note"
            }
            """
        )

        let artifact = viewArtifact.workerArtifact(index: 7)
        XCTAssertEqual(artifact.id, "harn-view-artifact:7")
        XCTAssertEqual(artifact.kind, "agent_note")
        XCTAssertEqual(artifact.title, "Agent Note")
    }

    func testSyntheticLifecycleProducesRunLogAndSnapshot() {
        let artifacts = WorkerArtifact.syntheticLifecycle(
            runPath: "/abs/run.json",
            snapshotPath: "/abs/snapshot.json"
        )
        XCTAssertEqual(artifacts.map(\.kind), ["run_log", "worker_snapshot"])
        XCTAssertEqual(artifacts.first?.path, "/abs/run.json")
        XCTAssertEqual(artifacts.last?.path, "/abs/snapshot.json")
    }

    func testSyntheticLifecycleSkipsBlankPaths() {
        let artifacts = WorkerArtifact.syntheticLifecycle(
            runPath: nil,
            snapshotPath: ""
        )
        XCTAssertTrue(artifacts.isEmpty)
    }

    func testHumanizedKind() {
        XCTAssertEqual(WorkerArtifact.humanizedKind("worker_snapshot"), "Worker Snapshot")
    }

    private func decodeViewArtifact(_ json: String) throws -> HarnRunViewArtifact {
        try JSONDecoder().decode(HarnRunViewArtifact.self, from: Data(json.utf8))
    }
}
