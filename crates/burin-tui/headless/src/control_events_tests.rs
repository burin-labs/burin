use serde_json::json;

use burin_tui_session_core::{DeliveryOutcome, PendingDelivery};

use super::{mark_accepted_stop, parse_control_events_arg, ControlEventKind, ControlPlan};

fn plan(raw: &str) -> ControlPlan {
    ControlPlan::parse(raw).expect("valid control plan")
}

#[test]
fn an_explicit_replacement_uses_the_runtime_goal_shape() {
    let mut controls = plan(
        r#"[{"afterToolCalls":1,"kind":"steer","text":"explain instead","goal":{"objective":" Explain without changes. "}}]"#,
    );
    let due = controls.take_due(1);
    assert_eq!(
        due[0].goal.as_ref().unwrap().objective,
        "Explain without changes."
    );
    for kind in ["stop", "queue"] {
        let raw = json!([{"afterToolCalls":1,"kind":kind,"text":"explain instead","goal":{"objective":"Explain without changes."}}]);
        assert!(
            ControlPlan::parse(&raw.to_string()).is_err(),
            "a replacement belongs to a steer"
        );
    }
    assert!(ControlPlan::parse(
        r#"[{"afterToolCalls":1,"kind":"steer","text":"explain instead","goal":{"objective":" "}}]"#
    )
    .is_err());
}

#[test]
fn a_stop_fires_only_once_its_tool_call_threshold_is_reached() {
    let mut plan = plan(r#"[{"afterToolCalls": 2, "kind": "stop"}]"#);
    assert!(plan.take_due(0).is_empty(), "no tool calls yet");
    assert!(plan.take_due(1).is_empty(), "one short of the threshold");
    let due = plan.take_due(2);
    assert_eq!(due.len(), 1);
    assert_eq!(due[0].kind, ControlEventKind::Stop);
    assert!(
        plan.take_due(3).is_empty(),
        "an event fires exactly once, never again on later counts"
    );
    assert!(!plan.has_pending());
}

#[test]
fn a_stop_sends_session_cancel_and_a_steer_sends_a_steer_delivery() {
    let mut plan = plan(
        r#"[{"afterToolCalls": 1, "kind": "steer", "text": "switch to auth_v2.go"},
            {"afterToolCalls": 3, "kind": "stop"}]"#,
    );
    let steer = plan.take_due(1).pop().expect("the steer is due");
    assert_eq!(steer.kind.method(), "session/prompt");
    assert_eq!(
        ControlPlan::message_blocks(&steer),
        vec![json!({ "type": "text", "text": "switch to auth_v2.go" })]
    );

    let stop = plan.take_due(3).pop().expect("the stop is due");
    assert_eq!(stop.kind.method(), "session/cancel");
}

/// A steer's receipt says what Harn did with it. "Sent" alone would read a
/// steer a stop withdrew, or one the run ended before answering, as delivered.
#[test]
fn a_steer_receipt_carries_harns_answer_or_says_it_never_came() {
    let mut plan = plan(
        r#"[{"afterToolCalls": 0, "kind": "steer", "text": "one"},
            {"afterToolCalls": 0, "kind": "steer", "text": "two"},
            {"afterToolCalls": 0, "kind": "steer", "text": "three"}]"#,
    );
    let due = plan.take_due(0);
    for (event, id) in due.iter().zip(["m-1", "m-2", "m-3"]) {
        plan.record_fired(event, 0, Some(id));
    }
    let pending = |request_id, message_id: &str| PendingDelivery {
        request_id,
        message_id: message_id.to_string(),
        delivery: burin_tui_protocol::PromptDelivery::Steer,
        text: String::new(),
        blocks: Vec::new(),
        objective: None,
        withdrawn: false,
    };
    plan.record_delivery(&pending(1, "m-1"), &DeliveryOutcome::Inserted);
    plan.record_delivery(
        &pending(2, "m-2"),
        &DeliveryOutcome::Withdrawn {
            reason: Some("request_cancelled".to_string()),
        },
    );
    plan.record_unanswered([pending(3, "m-3")].iter());

    let fired = plan.fired();
    assert_eq!(fired[0]["delivery"], json!("inserted"));
    assert_eq!(fired[1]["delivery"], json!("withdrawn"));
    assert_eq!(fired[1]["delivery_detail"], json!("request_cancelled"));
    assert_eq!(fired[2]["delivery"], json!("unanswered"));
}

#[test]
fn stop_accepted_requires_both_delivery_and_cancelled_prompt_result() {
    let mut plan =
        ControlPlan::parse(r#"[{"afterToolCalls":0,"kind":"stop"}]"#).expect("valid stop plan");
    let event = plan.take_due(0).pop().expect("stop is due");
    plan.record_fired(&event, 0, None);
    let mut receipt = plan.into_receipt();

    mark_accepted_stop(&mut receipt, Some(&json!({"stopReason": "end_turn"})));
    assert_eq!(receipt["stop_accepted"], json!(false));
    mark_accepted_stop(&mut receipt, Some(&json!({"stopReason": "cancelled"})));
    assert_eq!(receipt["stop_accepted"], json!(true));

    let mut unfired = ControlPlan::parse(r#"[{"afterToolCalls":1,"kind":"stop"}]"#)
        .expect("valid unfired plan")
        .into_receipt();
    mark_accepted_stop(&mut unfired, Some(&json!({"stopReason": "cancelled"})));
    assert_eq!(unfired["stop_accepted"], json!(false));
}

#[test]
fn events_fire_in_threshold_order_regardless_of_declaration_order() {
    let mut plan = plan(
        r#"[{"afterToolCalls": 5, "kind": "stop"},
            {"afterToolCalls": 1, "kind": "steer", "text": "first"}]"#,
    );
    let due = plan.take_due(9);
    assert_eq!(
        due.iter()
            .map(|event| event.after_tool_calls)
            .collect::<Vec<_>>(),
        vec![1, 5],
        "a single late read still delivers both, in threshold order"
    );
}

#[test]
fn an_unfired_event_is_reported_not_silently_dropped() {
    // The falsifier for the whole instrument: if control handling never runs,
    // the plan must say so out loud instead of producing an empty-but-green
    // receipt that reads exactly like a run whose stop was delivered.
    let mut plan = plan(r#"[{"afterToolCalls": 2, "kind": "stop"}]"#);
    let due = plan.take_due(0);
    assert!(due.is_empty());
    let receipt = plan.into_receipt();
    assert_eq!(receipt["fired"], json!([]));
    assert_eq!(
        receipt["unfired"],
        json!([{ "kind": "stop", "after_tool_calls": 2 }]),
        "an armed control that never fired is visible in the receipt"
    );
}

#[test]
fn a_fired_receipt_records_the_observed_count_not_just_the_threshold() {
    let mut plan = plan(r#"[{"afterToolCalls": 2, "kind": "stop"}]"#);
    // The driver can observe a jump past the threshold when two tool results
    // settle between polls. The receipt keeps both numbers so a reader can see
    // the control fired late rather than assuming it fired exactly on time.
    let event = plan.take_due(4).pop().expect("due");
    plan.record_fired(&event, 4, None);
    assert_eq!(plan.fired()[0]["after_tool_calls"], json!(2));
    assert_eq!(plan.fired()[0]["fired_at_tool_calls"], json!(4));
    assert_eq!(plan.fired()[0]["method"], json!("session/cancel"));
}

#[test]
fn a_steer_without_text_is_rejected_at_the_boundary() {
    let error = ControlPlan::parse(r#"[{"afterToolCalls": 1, "kind": "steer"}]"#)
        .expect_err("a textless steer is not a steer");
    assert!(
        error.to_string().contains("non-empty `text`"),
        "unexpected error: {error}"
    );
    assert!(
        ControlPlan::parse(r#"[{"afterToolCalls": 1, "kind": "steer", "text": "  "}]"#).is_err()
    );
}

#[test]
fn a_stop_with_text_is_rejected_rather_than_silently_ignored() {
    // `session/cancel` carries no content. Accepting text here would let an
    // eval author write a steer-shaped stop and never notice the text was
    // dropped on the wire.
    let error = ControlPlan::parse(r#"[{"afterToolCalls": 1, "kind": "stop", "text": "no"}]"#)
        .expect_err("stop takes no text");
    assert!(
        error.to_string().contains("no `text`"),
        "unexpected: {error}"
    );
}

#[test]
fn an_unknown_field_or_kind_is_a_hard_parse_error() {
    assert!(
        ControlPlan::parse(r#"[{"afterToolCalls": 1, "kind": "pause"}]"#).is_err(),
        "only stop and steer exist"
    );
    assert!(
        ControlPlan::parse(r#"[{"after_tool_calls": 1, "kind": "stop"}]"#).is_err(),
        "the field is camelCase; a snake_case typo must not arm an empty plan"
    );
    assert!(
        ControlPlan::parse(r#"[{"afterToolCalls": 1, "kind": "stop", "extra": 1}]"#).is_err(),
        "unknown fields are rejected so a misspelled control never reads as armed"
    );
}

#[test]
fn an_empty_plan_is_distinguishable_from_no_plan_at_all() {
    let plan = plan("[]");
    assert!(plan.is_empty());
    assert!(!plan.has_pending());
}

#[test]
fn the_cli_argument_accepts_inline_json_and_an_at_path() {
    let mut plan = parse_control_events_arg(r#"[{"afterToolCalls": 0, "kind": "stop"}]"#)
        .expect("inline json");
    assert_eq!(plan.take_due(0).len(), 1, "threshold 0 fires immediately");

    let dir = tempfile::tempdir().expect("tempdir");
    let path = dir.path().join("controls.json");
    std::fs::write(&path, r#"[{"afterToolCalls": 1, "kind": "stop"}]"#).expect("write");
    let mut from_file =
        parse_control_events_arg(&format!("@{}", path.display())).expect("file-backed plan");
    assert_eq!(from_file.take_due(1).len(), 1);

    assert!(
        parse_control_events_arg("@/nonexistent/controls.json").is_err(),
        "a missing control file must fail the run, not arm nothing"
    );
}
