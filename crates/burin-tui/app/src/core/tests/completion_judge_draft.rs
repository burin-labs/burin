//! The completion judge's veto must not leave its draft reading as the answer.
//!
//! Captured from the real event sequence: the model streams a conclusive
//! reply, the judge starts, the judge vetoes, and the re-ask's tool call and
//! text land underneath. Before bc#8747 both bubbles carried `streaming=true`
//! and nothing else, so the draft rendered exactly like a final answer and the
//! work below it read as the agent contradicting itself.

use super::*;
use burin_tui_state::{DraftState, TimelineKind};

fn agent_event(app: &mut App, params: serde_json::Value) {
    apply_render_event(
        app,
        &RenderEvent::Notification {
            method: burin_tui_protocol::method::HARN_AGENT_EVENT.to_string(),
            params,
        },
    );
}

fn running_app() -> App {
    let mut app = App::new();
    app.session_id = Some("s1".into());
    app.active_prompt_id = Some(7);
    app.runtime
        .set_status(burin_tui_state::AgentStatus::Running);
    app
}

fn stream(app: &mut App, text: &str) {
    apply_render_event(
        app,
        &RenderEvent::AgentMessageChunk {
            session_id: "s1".into(),
            text: text.into(),
        },
    );
}

fn assistant_bubbles(app: &App) -> Vec<(String, DraftState)> {
    app.timeline
        .iter()
        .filter_map(|item| match &item.kind {
            TimelineKind::Message(message)
                if message.role == burin_tui_state::MessageRole::Assistant =>
            {
                Some((message.text.clone(), message.draft_state))
            }
            _ => None,
        })
        .collect()
}

/// The phase names verification while the judge runs.
///
/// Already true before bc#8747 and asserted here so the other half cannot be
/// "fixed" by removing the hold: a draft marked as superseded while the status
/// line still claims the turn is waiting for a model is a different wrong
/// answer, not a repair.
#[test]
fn the_phase_names_verification_while_the_judge_runs() {
    let mut app = running_app();
    stream(&mut app, "Implemented it.");

    agent_event(&mut app, json!({"kind": "judge_started"}));

    let header = app
        .runtime
        .running_header(std::time::Instant::now())
        .expect("a running turn has a header");
    assert_eq!(header.phase.as_deref(), Some("Checking the work"));
}

#[test]
fn judge_decision_does_not_add_a_completion_notice() {
    let mut app = running_app();
    stream(&mut app, "Implemented it.");
    agent_event(&mut app, json!({"kind": "judge_started"}));
    agent_event(
        &mut app,
        json!({"kind": "judge_decision", "verdict": "continue", "source": "model"}),
    );
    assert!(!app.timeline.iter().any(|item| match &item.kind {
        TimelineKind::Notice(notice) => notice.text.contains("Reviewed the work"),
        _ => false,
    }));
}

/// The window the issue is actually about: the check is running and has not
/// decided, so the reply on screen is a candidate, not the answer.
///
/// This is the state a person sat in for "a minute or more" while the status
/// line said the work was being checked and the reply above it still read as
/// final.
#[test]
fn a_reply_reads_as_a_candidate_while_the_check_is_undecided() {
    let mut app = running_app();
    stream(&mut app, "Implemented it. Final verification passed.");

    agent_event(&mut app, json!({"kind": "judge_started"}));

    let bubbles = assistant_bubbles(&app);
    assert_eq!(bubbles.len(), 1);
    assert_eq!(
        bubbles[0].1,
        DraftState::UnderReview,
        "a reply the check can still send back is not the turn's answer yet"
    );
}

/// The decision: a vetoed draft is marked, and only the draft.
#[test]
fn a_vetoed_draft_is_marked_and_the_later_reply_is_not() {
    let mut app = running_app();
    stream(
        &mut app,
        "Implemented issue #8363. Final verification passed.",
    );

    agent_event(&mut app, json!({"kind": "judge_started"}));
    agent_event(
        &mut app,
        json!({"kind": "judge_decision", "verdict": "continue", "source": "model"}),
    );

    // The re-ask's work, which is what used to read as a contradiction.
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: "run".into(),
            raw_input: Some(json!({"command": "python3 -m pytest"})),
        },
    );
    stream(&mut app, "Also added the missing edge case.");

    let bubbles = assistant_bubbles(&app);
    assert_eq!(
        bubbles.len(),
        2,
        "expected a draft and a reply: {bubbles:?}"
    );
    assert_eq!(
        bubbles[0].1,
        DraftState::Superseded,
        "the vetoed draft must say the agent moved past it: {:?}",
        bubbles[0]
    );
    assert_eq!(
        bubbles[1].1,
        DraftState::Settled,
        "the reply written after the veto is not a draft: {:?}",
        bubbles[1]
    );
}

/// A verifier that rejects the work and ends the turn leaves an unverified
/// reply behind. It must not read as the answer, and it must not claim the
/// agent kept working either, because the turn is over.
#[test]
fn a_reply_the_verifier_rejected_is_marked_unverified() {
    let mut app = running_app();
    stream(&mut app, "Implemented it. Final verification passed.");

    agent_event(
        &mut app,
        json!({"kind": "reserved_terminal_verify", "phase": "verify_started"}),
    );
    agent_event(
        &mut app,
        json!({"kind": "reserved_terminal_verify", "phase": "verify_failed"}),
    );

    let bubbles = assistant_bubbles(&app);
    assert_eq!(bubbles.len(), 1);
    assert_eq!(
        bubbles[0].1,
        DraftState::Unverified,
        "a reply the verifier rejected must not read as the final answer"
    );
}

/// The negative control. A judge that PASSES leaves the reply standing as the
/// answer, so the marking measures the veto rather than the judge running at
/// all.
#[test]
fn a_passing_judge_leaves_the_reply_standing() {
    let mut app = running_app();
    stream(&mut app, "Implemented it.");

    agent_event(&mut app, json!({"kind": "judge_started"}));
    agent_event(
        &mut app,
        json!({"kind": "judge_decision", "verdict": "done", "source": "model"}),
    );
    // The label must not outlive the check that justified it.

    let bubbles = assistant_bubbles(&app);
    assert_eq!(bubbles.len(), 1);
    assert_eq!(
        bubbles[0].1,
        DraftState::Settled,
        "a passed review must leave the answer standing"
    );
}
