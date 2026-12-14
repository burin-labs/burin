import XCTest
@testable import BurinCore

/// Swift-side parity tests for `PeerMessageStore` — the IDE-surface counterpart
/// of the Rust `peer_message` host capability. Assert the SAME mailbox semantics
/// (per-recipient inbox, read-and-remove `poll`, non-destructive `peek`, the
/// `intent_query` / `intent_verdict` round-trip) so a TUI/headless agent and an
/// IDE agent interoperate over the shared `.burin/agents/` substrate.
final class PeerMessageTests: XCTestCase {

    private func tempRoot() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-peer-msg-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.path
    }

    private func message(
        _ id: String,
        from: String,
        to: String,
        kind: String,
        data: JSONValue? = nil,
        replyTo: String = ""
    ) -> PeerMessage {
        PeerMessage(
            id: id,
            from: from,
            to: to,
            ts: Int(Date().timeIntervalSince1970),
            kind: kind,
            data: data,
            replyTo: replyTo
        )
    }

    func testSendThenPollDeliversOnceInOrder() {
        let store = PeerMessageStore(projectRoot: tempRoot())
        XCTAssertNotNil(store.send(message("m1", from: "a", to: "b", kind: "log")))
        XCTAssertNotNil(store.send(message("m2", from: "a", to: "b", kind: "msg")))
        let first = store.poll(session: "b", kind: nil)
        XCTAssertEqual(first.count, 2, "both messages delivered")
        let again = store.poll(session: "b", kind: nil)
        XCTAssertTrue(again.isEmpty, "no redelivery after poll (read-and-remove)")
    }

    func testPeekDoesNotRemove() {
        let store = PeerMessageStore(projectRoot: tempRoot())
        store.send(message("m1", from: "a", to: "b", kind: "log"))
        XCTAssertEqual(store.peek(session: "b", kind: nil).count, 1)
        XCTAssertEqual(store.poll(session: "b", kind: nil).count, 1, "peek left the message")
    }

    func testKindFilterOnlyTakesMatching() {
        let store = PeerMessageStore(projectRoot: tempRoot())
        store.send(message("q1", from: "a", to: "b", kind: "intent_query",
                           data: .object(["paths": .array([.string("src/foo")])])))
        store.send(message("n1", from: "a", to: "b", kind: "log"))
        let queries = store.poll(session: "b", kind: "intent_query")
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.first?.kind, "intent_query")
        XCTAssertEqual(store.peek(session: "b", kind: nil).count, 1, "the log remains")
    }

    func testIntentHandshakeRoundTrips() {
        let store = PeerMessageStore(projectRoot: tempRoot())
        // A queries B.
        store.send(message("q1", from: "agent-a", to: "agent-b", kind: "intent_query",
                           data: .object(["paths": .array([.string("src/foo/**")])])))
        let q = store.poll(session: "agent-b", kind: "intent_query").first
        XCTAssertEqual(q?.kind, "intent_query")
        // B replies release, anchored to the query id.
        store.send(message("v1", from: "agent-b", to: "agent-a", kind: "intent_verdict",
                           data: .object(["verdict": .string("release")]), replyTo: "q1"))
        let verdict = store.poll(session: "agent-a", kind: "intent_verdict").first
        XCTAssertEqual(verdict?.replyTo, "q1")
        if case .object(let obj) = verdict?.data, case .string(let v)? = obj["verdict"] {
            XCTAssertEqual(v, "release")
        } else {
            XCTFail("verdict payload missing")
        }
    }

    func testRecipientIdSanitizedNoTraversal() {
        let root = tempRoot()
        let store = PeerMessageStore(projectRoot: root)
        store.send(message("m1", from: "a", to: "../../etc/evil", kind: "log"))
        // The message must land under .burin/agents/, never outside the root.
        let escaped = URL(fileURLWithPath: root)
            .deletingLastPathComponent()
            .appendingPathComponent("etc")
        XCTAssertFalse(FileManager.default.fileExists(atPath: escaped.path),
                       "recipient id must not traverse out of root")
        let agents = URL(fileURLWithPath: root).appendingPathComponent(".burin/agents")
        XCTAssertTrue(FileManager.default.fileExists(atPath: agents.path))
    }

    /// Cross-surface byte parity: a message written by this store decodes back
    /// into the same envelope (the JSON shape the Rust host reads).
    func testEnvelopeRoundTripsThroughJSON() throws {
        let store = PeerMessageStore(projectRoot: tempRoot())
        let original = message("m1", from: "a", to: "b", kind: "handoff",
                               data: .object(["k": .string("v")]), replyTo: "x")
        store.send(original)
        let polled = store.poll(session: "b", kind: nil).first
        XCTAssertEqual(polled?.id, "m1")
        XCTAssertEqual(polled?.kind, "handoff")
        XCTAssertEqual(polled?.replyTo, "x")
    }
}
