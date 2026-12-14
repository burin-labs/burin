use super::*;

fn call(responder: &BurinHostResponder, args: Value) -> HostResponse {
    responder.respond(
        "host/call",
        &json!({ "name": "project.peer_message", "args": args }),
    )
}

#[test]
fn send_requires_named_sender_and_recipient() {
    let dir = TempDir::new().unwrap();
    let responder = responder(dir.path());

    for args in [
        json!({ "op": "send", "to": "agent-b" }),
        json!({ "op": "send", "from": "  ", "to": "agent-b" }),
        json!({ "op": "send", "from": "agent-a" }),
        json!({ "op": "send", "from": "agent-a", "to": 42 }),
    ] {
        assert!(matches!(
            call(&responder, args),
            HostResponse::Err {
                code: JSONRPC_INVALID_PARAMS,
                ..
            }
        ));
    }

    assert!(
        !dir.path().join(".burin/agents/agent-b.inbox").exists(),
        "invalid messages must not create inbox state"
    );
}

#[test]
fn reads_require_session_identity_and_known_operation() {
    let dir = TempDir::new().unwrap();
    let responder = responder(dir.path());

    for args in [
        json!({ "op": "poll" }),
        json!({ "op": "peek", "session_id": "\n " }),
        json!({ "op": "peke", "session_id": "agent-a" }),
        json!({ "op": 42, "session_id": "agent-a" }),
    ] {
        assert!(matches!(
            call(&responder, args),
            HostResponse::Err {
                code: JSONRPC_INVALID_PARAMS,
                ..
            }
        ));
    }
}
