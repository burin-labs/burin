//! `state_update` reports a turn no request of ours spans: one Harn opened for
//! a delivery prompt. A replayed one describes a past turn and must not start
//! or end a live one.

use super::*;

fn state_frame(update: Value) -> String {
    let mut update = update;
    update["sessionUpdate"] = json!("state_update");
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": { "sessionId": "s1", "update": update },
    })
    .to_string()
}

fn turn_state(update: Value) -> Option<HarnTurnState> {
    match decode_frame(&state_frame(update)) {
        RenderEvent::TurnState { session_id, state } => {
            assert_eq!(session_id, "s1");
            Some(state)
        }
        _ => None,
    }
}

#[test]
fn a_live_state_update_decodes_the_turn_it_reports() {
    assert_eq!(
        turn_state(json!({ "state": "running" })),
        Some(HarnTurnState::Running)
    );
    assert_eq!(
        turn_state(json!({
            "state": "idle",
            "stopReason": "end_turn",
            "_meta": { "harn": { "terminal": { "kind": "natural" } } },
        })),
        Some(HarnTurnState::Idle {
            result: json!({
                "stopReason": "end_turn",
                "_meta": { "harn": { "terminal": { "kind": "natural" } } },
            }),
        }),
        "the idle result has the prompt response's shape"
    );
    assert_eq!(
        turn_state(json!({
            "state": "idle",
            "error": { "code": -32603, "message": "provider failed", "data": { "x": 1 } },
        })),
        Some(HarnTurnState::Failed {
            code: -32603,
            message: "provider failed".to_string(),
            data: Some(json!({ "x": 1 })),
        })
    );
}

#[test]
fn a_replayed_state_update_does_not_drive_a_live_turn() {
    assert_eq!(
        turn_state(json!({ "state": "running", "_meta": { "harn": { "replayed": true } } })),
        None,
        "a replayed turn start must not open a live turn"
    );
}
