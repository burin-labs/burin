use super::*;

#[test]
fn rejects_missing_identity_without_writing_a_lease() {
    let dir = TempDir::new().unwrap();
    let responder = responder(dir.path());

    for operation in ["peers", "claim", "heartbeat", "release"] {
        for session_id in [Value::Null, json!(""), json!("  \n"), json!(42)] {
            let response = responder.respond(
                "host/call",
                &json!({
                    "name": "project.peer_presence",
                    "args": { "op": operation, "session_id": session_id }
                }),
            );
            assert!(
                matches!(
                    response,
                    HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        ..
                    }
                ),
                "invalid identity must fail at the host boundary: {response:?}"
            );
        }
    }

    assert!(
        !dir.path()
            .join(".burin/agents/session.presence.json")
            .exists(),
        "an invalid caller must not publish shared anonymous coordination state"
    );
}

#[test]
fn rejects_unknown_or_wrong_typed_operation() {
    let dir = TempDir::new().unwrap();
    let responder = responder(dir.path());

    for operation in [json!("claime"), json!(42)] {
        let response = responder.respond(
            "host/call",
            &json!({
                "name": "project.peer_presence",
                "args": { "op": operation, "session_id": "agent-x" }
            }),
        );
        assert!(matches!(
            response,
            HostResponse::Err {
                code: JSONRPC_INVALID_PARAMS,
                ..
            }
        ));
    }
}
