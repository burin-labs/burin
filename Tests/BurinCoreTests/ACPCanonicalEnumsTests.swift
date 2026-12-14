import Foundation
import XCTest

@testable import BurinCore

/// Guards the wire representation of the canonical ACP enums defined
/// in `Sources/BurinCore/ACP/ACPProtocol.swift`. These values must
/// match the Rust serde output from `crates/harn-vm/src/agent_events.rs`
/// and `tool_annotations.rs` byte-for-byte — a typo in either side's
/// string would silently desynchronize without a compile error.
final class ACPCanonicalEnumsTests: XCTestCase {
    func testSessionUpdateDecodesCanonicalWireStrings() throws {
        let pairs: [(String, ACPSessionUpdate)] = [
            ("\"agent_message_chunk\"", .agentMessageChunk),
            ("\"agent_thought_chunk\"", .agentThoughtChunk),
            ("\"tool_call\"", .toolCall),
            ("\"tool_call_update\"", .toolCallUpdate),
            ("\"plan\"", .plan),
            ("\"available_commands_update\"", .availableCommandsUpdate)
        ]
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for (wire, expected) in pairs {
            let data = Data(wire.utf8)
            let decoded = try decoder.decode(ACPSessionUpdate.self, from: data)
            XCTAssertEqual(decoded, expected, "wire '\(wire)' must decode to \(expected)")
            let reencoded = try encoder.encode(decoded)
            XCTAssertEqual(
                String(data: reencoded, encoding: .utf8),
                wire,
                "round-trip of \(expected) must preserve canonical wire string"
            )
        }
    }

    func testToolKindDecodesAllNineACPValues() throws {
        let pairs: [(String, ACPToolKind)] = [
            ("\"read\"", .read),
            ("\"edit\"", .edit),
            ("\"delete\"", .delete),
            ("\"move\"", .move),
            ("\"search\"", .search),
            ("\"execute\"", .execute),
            ("\"think\"", .think),
            ("\"fetch\"", .fetch),
            ("\"other\"", .other)
        ]
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for (wire, expected) in pairs {
            let decoded = try decoder.decode(ACPToolKind.self, from: Data(wire.utf8))
            XCTAssertEqual(decoded, expected)
            let reencoded = try encoder.encode(decoded)
            XCTAssertEqual(String(data: reencoded, encoding: .utf8), wire)
        }
    }

    func testToolCallStatusWireRepresentationMatchesRust() throws {
        let pairs: [(String, ACPToolCallStatus)] = [
            ("\"pending\"", .pending),
            ("\"in_progress\"", .inProgress),
            ("\"completed\"", .completed),
            ("\"failed\"", .failed)
        ]
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        for (wire, expected) in pairs {
            let decoded = try decoder.decode(ACPToolCallStatus.self, from: Data(wire.utf8))
            XCTAssertEqual(decoded, expected)
            let reencoded = try encoder.encode(decoded)
            XCTAssertEqual(String(data: reencoded, encoding: .utf8), wire)
        }
    }

    /// Guards against a typo like `"inProgress"` slipping into the
    /// raw-value literal. A canonical ACP value like `"in_progress"`
    /// must not decode if the enum is misspelled on either side.
    func testToolCallStatusRejectsCamelCaseVariant() {
        let decoder = JSONDecoder()
        XCTAssertThrowsError(
            try decoder.decode(ACPToolCallStatus.self, from: Data("\"inProgress\"".utf8)),
            "camelCase 'inProgress' must NOT decode — canonical ACP wire is snake_case 'in_progress'"
        )
    }
}
