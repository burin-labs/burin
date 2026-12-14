use burin_tui_protocol::{decode_agent_event, AgentEventInfo};
use serde_json::json;

#[test]
fn decodes_agent_terminal_typed_checkpoint() {
    let params = json!({
        "sessionId": "s1",
        "kind": "typed_checkpoint",
        "checkpoint": {
            "schema": "harn.agent_terminal.v1",
            "terminal": {
                "kind": "policy_stop",
                "reason": "post_turn_stop",
                "owner": "policy",
            },
            "final_status": "done",
            "stop_reason": "post_turn_stop",
        }
    });
    assert_eq!(
        decode_agent_event(&params),
        Some(AgentEventInfo::AgentTerminal {
            terminal: params["checkpoint"]["terminal"].clone(),
            goal_outcome: None,
        })
    );
}
