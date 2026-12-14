//
//  SubagentHandleTests.swift
//  BurinAppTests
//
//  Codable round-trip and status-mapping coverage for the persisted
//  resumable-child checkpoint payload.
//

@testable import BurinApp
import XCTest

final class SubagentHandleTests: XCTestCase {
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()

    // MARK: - Wire shape

    func testEncodesToSnakeCaseChildSessionIdWireKey() throws {
        let handle = SubagentHandle(
            handle: "wkr_a1f3",
            childSessionId: "sess_xyz",
            status: .running,
            summary: "investigate-callers"
        )
        let data = try encoder.encode(handle)
        let json = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        XCTAssertTrue(
            json.contains("\"child_session_id\""),
            "wire key must be `child_session_id` (the issue's documented JSON envelope), not `childSessionId`"
        )
        XCTAssertEqual(
            json,
            "{\"child_session_id\":\"sess_xyz\",\"handle\":\"wkr_a1f3\",\"status\":\"running\",\"summary\":\"investigate-callers\"}"
        )
    }

    func testRoundTripsThroughCodable() throws {
        let handle = SubagentHandle(
            handle: "wkr_b8c2",
            childSessionId: "sess_abc",
            status: .suspended,
            summary: "waiting on review"
        )
        let data = try encoder.encode(handle)
        let decoded = try decoder.decode(SubagentHandle.self, from: data)
        XCTAssertEqual(decoded, handle)
    }

    func testNilChildSessionIdEncodesAsNullAndDecodesBack() throws {
        // Short-lived children that finished before getting a session id
        // are still useful to record — the restore path treats them as
        // already-closed.
        let handle = SubagentHandle(
            handle: "wkr_e991",
            childSessionId: nil,
            status: .completed,
            summary: "quick lookup"
        )
        let data = try encoder.encode(handle)
        let decoded = try decoder.decode(SubagentHandle.self, from: data)
        XCTAssertEqual(decoded, handle)
        XCTAssertNil(decoded.childSessionId)
    }

    // MARK: - Status vocabulary

    func testKnownStatusStringsDecodeToTypedCases() throws {
        let pairs: [(String, SubagentHandleStatus)] = [
            ("running", .running),
            ("progressed", .progressed),
            ("suspended", .suspended),
            ("completed", .completed),
            ("failed", .failed),
            ("stopped", .stopped),
            ("cancelled", .cancelled),
            ("canceled", .cancelled), // American spelling tolerated on input
            ("awaiting", .awaiting),
            ("awaiting_input", .awaitingInput)
        ]
        for (raw, expected) in pairs {
            let json = Data("\"\(raw)\"".utf8)
            let decoded = try decoder.decode(SubagentHandleStatus.self, from: json)
            XCTAssertEqual(decoded, expected, "raw status '\(raw)' should decode to \(expected)")
        }
    }

    func testUnknownStatusStringPreservedAsRaw() throws {
        let json = Data("\"newstate\"".utf8)
        let decoded = try decoder.decode(SubagentHandleStatus.self, from: json)
        if case .unknown(let raw) = decoded {
            XCTAssertEqual(raw, "newstate")
        } else {
            XCTFail("expected .unknown(\"newstate\"), got \(decoded)")
        }
    }

    func testStatusEncodesAsRawString() throws {
        let cases: [SubagentHandleStatus] = [.running, .suspended, .completed, .unknown("newstate")]
        for status in cases {
            let data = try encoder.encode(status)
            let json = try XCTUnwrap(String(bytes: data, encoding: .utf8))
            XCTAssertEqual(json, "\"\(status.rawValue)\"")
        }
    }

    // MARK: - SavedConversation backward compatibility

    func testSavedConversationLoadsOldFormatWithoutChildren() throws {
        // Saved conversations from before child checkpoints don't carry
        // the `children` array. The decoder accepts that shape and yields
        // `nil`, leaving restore with no child set to reconcile.
        let oldFormat = Data("""
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "title": "Old conversation",
          "messages": [],
          "createdAt": 768355200,
          "updatedAt": 768355200,
          "tokenCount": 0
        }
        """.utf8)
        let decoded = try decoder.decode(SavedConversation.self, from: oldFormat)
        XCTAssertNil(decoded.children)
    }

    func testSavedConversationRoundTripsChildren() throws {
        let handles = [
            SubagentHandle(handle: "wkr_a", childSessionId: "sess_1", status: .running, summary: "a"),
            SubagentHandle(handle: "wkr_b", childSessionId: nil, status: .suspended, summary: "b")
        ]
        let conversation = SavedConversation(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            title: "With children",
            children: handles
        )
        let data = try encoder.encode(conversation)
        let json = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"children\""))
        XCTAssertFalse(json.contains("pendingChildHandles"))
        let decoded = try decoder.decode(SavedConversation.self, from: data)
        XCTAssertEqual(decoded.children, handles)
    }
}
