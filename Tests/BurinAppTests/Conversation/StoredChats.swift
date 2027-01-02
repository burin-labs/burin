import Foundation
@testable import BurinCore
@testable import BurinApp

/// Puts a chat in a project's store without running an agent. The project's own
/// session server writes it, so the rows are what this Harn version stores.
@MainActor
enum StoredChats {
    static func add(_ question: String, reply: String, to folder: URL) async throws -> String {
        let root = HarnCanonicalSessionStore(projectRoot: folder).projectRoot.path
        let client = try await CompanionWorkspaces.canonicalClient(projectRoot: root)
        let session = UUID().uuidString.lowercased()
        let row = ["id": session, "session_type": "user", "cwd": root, "project_scope": root]
        _ = try await client.sendRaw(method: "POST", path: "/v1/session-store/sessions", body: JSONEncoder().encode(row))
        for (role, text) in [("user", question), ("assistant", reply)] {
            _ = try await client.sendRaw(
                method: "POST", path: "/v1/session-store/sessions/\(session)/events",
                body: JSONEncoder().encode(message(text, from: role, in: session))
            )
        }
        return session
    }

    /// The same fields that a finished turn leaves.
    private static func message(_ text: String, from role: String, in session: String) -> ACPValue {
        let id = ACPValue.string(UUID().uuidString)
        let source = ACPValue.string(UUID().uuidString.lowercased())
        let block = ACPValue.object(["type": .string("text"), "text": .string(text), "visibility": .string("public")])
        return .object([
            "kind": .object(["kind": .string("message")]),
            "actor": .string(role),
            "headers": .object([
                "harn.agent_session_event.schema": .string("2"),
                "harn.canonical_origin_session_id": .string(session),
                "message_id": id,
                "source_event_id": source
            ]),
            "payload": .object([
                "record": .string("transcript"),
                "transcript_event": .object([
                    "id": source, "kind": .string("message"), "role": .string(role), "text": .string(text),
                    "visibility": .string("public"), "blocks": .array([block])
                ]),
                "raw_message": .object([
                    "role": .string(role), "messageId": id,
                    "content": .array([.object(["type": .string("text"), "text": .string(text)])])
                ])
            ])
        ])
    }
}
