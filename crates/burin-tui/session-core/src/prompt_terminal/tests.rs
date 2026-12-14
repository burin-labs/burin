use burin_tui_protocol::{method, HarnAgentTerminalKind, RenderEvent};
use serde_json::{json, Value};

use crate::TurnAccumulator;

fn terminal() -> Value {
    json!({"kind":"natural", "owner":"agent", "reason":"end_turn"})
}

fn checkpoint(outcome: Option<Value>) -> RenderEvent {
    let mut receipt = json!({"schema":"harn.agent_terminal.v1", "terminal":terminal()});
    if let Some(outcome) = outcome {
        receipt["goal_outcome"] = outcome;
    }
    RenderEvent::Notification {
        method: method::HARN_AGENT_EVENT.to_string(),
        params: json!({"sessionId":"session", "kind":"typed_checkpoint", "checkpoint":receipt}),
    }
}

fn response(outcome: Option<Value>) -> Value {
    let mut result = json!({"stopReason":"end_turn", "_meta":{"harn":{"terminal":terminal()}}});
    if let Some(outcome) = outcome {
        result["_meta"]["harn"]["goal_outcome"] = outcome;
    }
    result
}

#[test]
fn owning_goal_assessments_survive_checkpoint_receipts_and_prompt_fallback() {
    for kind in ["not_achieved", "unknown"] {
        let outcome = json!({"kind":kind, "reason":"goal_assessed", "evidence_id":"assessment-1",
            "requirements":null, "future_detail":{"retained":true}});
        let mut checkpoint_turn = TurnAccumulator::default();
        checkpoint_turn.apply(checkpoint(Some(outcome.clone())), None);
        assert_eq!(checkpoint_turn.goal_outcome, Some(outcome.clone()));
        let held = checkpoint_turn.prompt_terminal_receipt();
        assert_eq!(held.goal_outcome, Some(outcome.clone()));

        let mut fallback_turn = TurnAccumulator::default();
        assert_eq!(
            fallback_turn.adopt_prompt_result(&response(Some(outcome.clone()))),
            Some(HarnAgentTerminalKind::Natural)
        );
        assert_eq!(fallback_turn.goal_outcome, Some(outcome.clone()));
        assert_eq!(
            fallback_turn.prompt_terminal_receipt().goal_outcome,
            Some(outcome.clone())
        );
        let mut held = held;
        held.adopt_prompt_result(&response(Some(json!({"kind":"achieved"}))));
        assert_eq!(held.goal_outcome, Some(outcome));
    }
}

#[test]
fn successful_delivery_never_manufactures_an_absent_or_null_goal_assessment() {
    for outcome in [None, Some(Value::Null)] {
        let mut turn = TurnAccumulator::default();
        turn.observe_runtime_reply(Some(&json!("Delivered response")));
        turn.apply(checkpoint(outcome.clone()), None);
        assert!(turn.has_final_response());
        assert_eq!(turn.goal_outcome, outcome);
        assert_eq!(turn.prompt_terminal_receipt().goal_outcome, outcome);
        turn.adopt_prompt_result(&response(Some(json!({"kind":"achieved"}))));
        assert_eq!(
            turn.goal_outcome, outcome,
            "checkpoint authority must remain intact"
        );

        let mut fallback = TurnAccumulator::default();
        fallback.adopt_prompt_result(&response(outcome.clone()));
        assert_eq!(fallback.goal_outcome, outcome);
        assert_eq!(fallback.prompt_terminal_receipt().goal_outcome, outcome);
    }
    let mut turn = TurnAccumulator::default();
    turn.adopt_prompt_result(&json!({"stopReason":"end_turn", "_meta":{"harn":{
        "goal_outcome":{"kind":"achieved"}
    }}}));
    assert_eq!(turn.terminal_outcome, None);
    assert_eq!(
        turn.goal_outcome, None,
        "an unbound goal is not a prompt terminal receipt"
    );
}

#[test]
fn a_held_prompt_receipt_keeps_its_assessment_when_the_live_turn_is_replaced() {
    let outcome = json!({"kind":"not_achieved", "reason":"requirements_unmet"});
    let mut turn = TurnAccumulator::default();
    turn.apply(checkpoint(Some(outcome.clone())), None);
    let mut held = turn.prompt_terminal_receipt();
    turn = TurnAccumulator::default();
    held.adopt_prompt_result(&response(Some(json!({"kind":"achieved"}))));
    assert_eq!(held.goal_outcome, Some(outcome));
    assert_eq!(turn.goal_outcome, None);
}
