use burin_tui_headless::engine_driver::{agent_turn_to_value, AgentTurn};
use serde_json::json;

#[test]
fn print_json_exposes_harn_terminal_truth() {
    let terminal = json!({
        "kind": "policy_stop",
        "reason": "post_turn_stop",
        "owner": "policy",
    });
    let turn = AgentTurn {
        completed: false,
        incomplete_reason: Some("agent_terminal_policy_stop".to_string()),
        terminal_outcome: Some(terminal.clone()),
        assistant_text: "I stopped before verification.".to_string(),
        ..Default::default()
    };
    let value = agent_turn_to_value(&turn, "task");
    assert_eq!(value["terminal"], terminal);
    assert_eq!(value["completed"], json!(false));
}
