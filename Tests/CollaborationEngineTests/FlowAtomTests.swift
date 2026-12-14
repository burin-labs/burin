import XCTest
import Crypto
@testable import CollaborationEngine

final class FlowAtomTests: XCTestCase {
    func testYATAInsertConvertsCharacterOffsetToByteOffset() throws {
        let event = try FlowAtom.fromYATAInsert(
            documentBefore: "éx",
            characterOffset: 1,
            text: "!",
            context: fixedContext(path: "Sources/File.swift"),
            signer: fixedSigner()
        )

        XCTAssertEqual(event.path, "Sources/File.swift")
        XCTAssertEqual(event.siteId, "site-a")
        XCTAssertEqual(event.atom.ops, [FlowTextOp(kind: .insert, offset: 2, content: "!")])
        XCTAssertEqual(event.atom.id.count, 64)
        XCTAssertEqual(Data(base64Encoded: event.atom.signature.principalKey)?.count, 32)
        XCTAssertEqual(Data(base64Encoded: event.atom.signature.principalSig)?.count, 64)
    }

    func testYATADeleteCarriesRemovedContentForConstructiveInverse() throws {
        let event = try FlowAtom.fromYATADelete(
            documentBefore: "aébc",
            characterOffset: 1,
            length: 2,
            context: fixedContext(path: "file.txt"),
            signer: fixedSigner()
        )

        XCTAssertEqual(event.atom.ops, [FlowTextOp(kind: .delete, offset: 1, content: "éb")])
    }

    func testAtomIdIsIndependentOfSigningKeys() throws {
        let provenance = fixedProvenance()
        let ops = [FlowTextOp(kind: .insert, offset: 0, content: "hello")]
        let atomA = try FlowAtom(ops: ops, provenance: provenance, signer: fixedSigner(seed: 1))
        let atomB = try FlowAtom(ops: ops, provenance: provenance, signer: fixedSigner(seed: 3))

        XCTAssertEqual(atomA.id, atomB.id)
        XCTAssertNotEqual(atomA.signature.principalKey, atomB.signature.principalKey)
    }

    func testJSONMatchesHarnAtomShape() throws {
        let atom = try FlowAtom(
            ops: [FlowTextOp(kind: .insert, offset: 4, content: "x")],
            parents: [String(repeating: "a", count: 64)],
            provenance: fixedProvenance(toolCallId: "tool-1"),
            signer: fixedSigner()
        )
        let data = try JSONEncoder().encode(atom)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let provenance = try XCTUnwrap(json["provenance"] as? [String: Any])
        let signature = try XCTUnwrap(json["signature"] as? [String: Any])
        let ops = try XCTUnwrap(json["ops"] as? [[String: Any]])

        XCTAssertEqual(ops.first?["kind"] as? String, "insert")
        XCTAssertEqual(provenance["agent_run_id"] as? String, "run-1")
        XCTAssertEqual(provenance["tool_call_id"] as? String, "tool-1")
        XCTAssertNotNil(signature["principal_key"])
        XCTAssertNil(json["inverse_of"])
    }

    private func fixedProvenance(toolCallId: String? = nil) -> FlowProvenance {
        FlowProvenance(
            principal: "principal-1",
            persona: "user",
            agentRunId: "run-1",
            toolCallId: toolCallId,
            traceId: "trace-1",
            transcriptRef: "transcript-1",
            timestamp: "2026-04-25T12:00:00Z"
        )
    }

    private func fixedContext(path: String) -> FlowAtomBuildContext {
        FlowAtomBuildContext(path: path, siteId: "site-a", provenance: fixedProvenance())
    }

    private func fixedSigner(seed: UInt8 = 1) throws -> FlowAtomSigner {
        let principal = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: seed, count: 32))
        let persona = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: seed + 1, count: 32))
        return FlowAtomSigner(principalKey: principal, personaKey: persona)
    }
}
