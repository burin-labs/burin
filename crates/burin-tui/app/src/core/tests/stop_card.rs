use super::super::actions::{confirm_modal, dismiss_modal};
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_render::{spend::stop_card_request, ApprovalRequest, ApprovalState};
use burin_tui_session_core::BudgetCeilingFacts;
use burin_tui_state::{AgentStatus, SpendLimits};
use serde_json::{json, Value};

fn spend_stop_card(limits: SpendLimits) -> ApprovalRequest {
    let facts = BudgetCeilingFacts {
        kind: Some("llm_cost_usd".to_string()),
        spent_usd: Some(1.05),
        ..Default::default()
    };
    stop_card_request(facts, limits)
}

#[test]
fn stop_card_raise_bumps_cap_and_finishes_turn() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(9);
    app.runtime.set_spend_limits(SpendLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
    });
    // Raise is the last option; it has to be chosen explicitly.
    let card = spend_stop_card(app.runtime.spend_limits());
    park_approval(&mut app, card, Value::Null);
    app.approval.as_mut().expect("stop card").state = ApprovalState::with_selected(2);
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    confirm_modal(&mut app, &transport).expect("confirm raise");
    // Cap doubled, modal cleared, turn finalized (idle).
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(2.0));
    assert_eq!(
        app.spend_ceiling_source.setting_name(),
        "the raise-limit action in this session"
    );
    assert!(app.approval.is_none());
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    assert!(app.notice_text().unwrap().contains("raised"));
}

#[test]
fn stop_card_raise_rearms_live_harn_budget() {
    // burin#1561: "Raise limit & continue" must re-arm harn's live ceiling so a
    // resubmit has headroom — otherwise the raised cap only seeds a future spawn
    // and the resubmit re-trips the exhausted ceiling immediately.
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.session_id = Some("sess-1".to_string());
    app.active_prompt_id = Some(9);
    app.runtime.set_spend_limits(SpendLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
    });
    // Raise is the last option; it has to be chosen explicitly.
    let card = spend_stop_card(app.runtime.spend_limits());
    park_approval(&mut app, card, Value::Null);
    app.approval.as_mut().expect("stop card").state = ApprovalState::with_selected(2);
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    confirm_modal(&mut app, &transport).expect("confirm raise");
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(2.0));
    assert!(app.notice_text().unwrap().contains("Resubmit to continue"));

    // The raised cap was pushed to the live session as a `session/set_budget`
    // notification carrying the doubled ceiling.
    let frame = req_rx.try_recv().expect("a set_budget frame was sent");
    assert_eq!(frame["method"], json!("session/set_budget"));
    assert!(frame.get("id").is_none(), "set_budget is a notification");
    assert_eq!(frame["params"]["llm_cost_usd"], json!(2.0));
}

#[test]
fn stop_card_stop_finalizes_turn_without_raising() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(9);
    let limits = SpendLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
    };
    app.runtime.set_spend_limits(limits);
    // "Stop" is the card's default highlight.
    app.approval = Some(PendingApproval {
        request: spend_stop_card(limits),
        state: ApprovalState::new(),
        wire_id: Value::Null,
        reply_kind: crate::core::app::ApprovalReplyKind::AcpPermission,
        program_reply: None,
        grants_workspace_trust: false,
        session_command: None,
        tool_call_id: None,
    });
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    confirm_modal(&mut app, &transport).expect("confirm stop");
    // Cap unchanged, turn finalized.
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(1.0));
    assert!(app.approval.is_none());
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert!(app.notice_text().unwrap().contains("Stopped"));
}

/// The line that stays after the card names the limit that ended the run, and
/// the commands that lead on from it.
#[test]
fn a_closed_stop_card_names_its_own_limit_and_the_way_on() {
    for (kind, limit, limit_command, model_command) in [
        ("max_iterations", "96 steps", false, true),
        ("wall_clock", "time limit", false, true),
        ("llm_tokens", "50,000-token", true, true),
        ("unpriced_call", "no known price", false, true),
        (
            "reserved_terminal_verify_failed",
            "still failing",
            false,
            true,
        ),
        ("llm_cost_usd", "$1.00", true, false),
    ] {
        let (transport, _req_rx) = ChannelTransport::for_test();
        let mut app = App::new();
        app.active_prompt_id = Some(9);
        let facts = BudgetCeilingFacts {
            kind: Some(kind.to_string()),
            max_iterations: Some(96),
            spent_usd: Some(1.05),
            ..Default::default()
        };
        let limits = SpendLimits {
            max_cost_usd: Some(1.0),
            max_tokens: Some(50_000),
        };
        park_approval(&mut app, stop_card_request(facts, limits), Value::Null);

        dismiss_modal(&mut app, &transport).expect("stop");
        let notice = app.notice_text().expect("closing line");
        assert!(notice.contains(limit), "{kind}: {notice}");
        assert_eq!(notice.contains("/limit"), limit_command, "{kind}: {notice}");
        assert_eq!(notice.contains("/model"), model_command, "{kind}: {notice}");
    }
}

#[test]
fn stop_card_dismiss_is_equivalent_to_stop() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(9);
    let limits = SpendLimits {
        max_cost_usd: Some(1.0),
        max_tokens: None,
    };
    app.runtime.set_spend_limits(limits);
    park_approval(&mut app, spend_stop_card(limits), Value::Null);
    app.runtime.set_status(AgentStatus::AwaitingApproval);

    dismiss_modal(&mut app, &transport).expect("dismiss");
    assert_eq!(app.runtime.spend_limits().max_cost_usd, Some(1.0));
    assert!(app.approval.is_none());
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
}
