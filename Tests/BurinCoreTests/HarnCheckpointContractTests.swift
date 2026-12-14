import Foundation
import XCTest
@testable import BurinCore

final class HarnCheckpointContractTests: XCTestCase {
    func testIDEProjectionMatchesCrossSurfaceCheckpointContract() throws {
        let fixture = try Self.fixture()
        XCTAssertEqual(fixture.owner, "harn")
        XCTAssertEqual(fixture.reviewPolarity, "apply_then_discard")
        XCTAssertEqual(fixture.checkpointIdentity, "acp_tool_call_id")
        XCTAssertEqual(HarnCheckpointContract.restoreToolCallMethod, fixture.restore.method)

        let params = try XCTUnwrap(HarnCheckpointContract.restoreToolCallParams(
            sessionId: fixture.restore.sessionId,
            toolCallId: fixture.restore.toolCallId,
            paths: fixture.restore.paths
        ).objectValue)
        XCTAssertEqual(params["sessionId"]?.stringValue, fixture.restore.sessionId)
        XCTAssertEqual(params["toolCallId"]?.stringValue, fixture.restore.toolCallId)
        XCTAssertEqual(params["paths"]?.arrayValue?.compactMap(\.stringValue), fixture.restore.paths)

        let summary = try HarnCheckpointContract.restoreToolCallSummary(from: .object([
            "toolCallId": .string(fixture.restore.result.toolCallId),
            "restoredPaths": .array(fixture.restore.result.restoredPaths.map(ACPValue.string)),
            "skippedPathsWithReasons": .array([])
        ]))
        XCTAssertEqual(summary.toolCallId, fixture.restore.toolCallId)
        XCTAssertEqual(summary.restoredPaths, fixture.restore.paths)
        XCTAssertEqual(summary.skippedPathsWithReasons, [])
    }

    func testIDERestoreResultFailsClosedWithoutCheckpointIdentity() {
        XCTAssertThrowsError(try HarnCheckpointContract.restoreToolCallSummary(from: .object([
            "restoredPaths": .array([]),
            "skippedPathsWithReasons": .array([])
        ]))) { error in
            XCTAssertEqual(error as? HarnCheckpointContractError, .malformedRestoreResult)
        }
    }

    private static func fixture() throws -> CheckpointContractFixture {
        let source = URL(fileURLWithPath: #filePath)
        let root = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("spec/checkpoint-contract.json"))
        return try JSONDecoder().decode(CheckpointContractFixture.self, from: data)
    }
}

private struct CheckpointContractFixture: Decodable {
    let owner: String
    let reviewPolarity: String
    let checkpointIdentity: String
    let restore: CheckpointRestoreFixture

    enum CodingKeys: String, CodingKey {
        case owner
        case reviewPolarity = "review_polarity"
        case checkpointIdentity = "checkpoint_identity"
        case restore
    }
}

private struct CheckpointRestoreFixture: Decodable {
    let method: String
    let sessionId: String
    let toolCallId: String
    let paths: [String]
    let result: CheckpointRestoreResultFixture

    enum CodingKeys: String, CodingKey {
        case method
        case sessionId = "session_id"
        case toolCallId = "tool_call_id"
        case paths
        case result
    }
}

private struct CheckpointRestoreResultFixture: Decodable {
    let toolCallId: String
    let restoredPaths: [String]
}
