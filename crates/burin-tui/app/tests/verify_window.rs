//! bc#6934: Harn's end-of-turn review must reach the header and scrollback.
//!
//! The verifier and completion judge hold the turn open without a tool row or
//! streamed text, so before this the TUI showed a bare `Working` spinner for
//! the whole window. These drive real `_harn/agentEvent` notifications through
//! `apply_render_event` — the production routing — rather than calling the
//! presenter directly, so the assertions cover the path a live frame takes.
//!
//! `running_phase` is what `activity_label` renders after the `·`, which
//! `view::tests::running_header_uses_live_spinner_frame` already pins. Together
//! they close the path from wire frame to the line a user reads.

use std::time::Instant;

use burin_tui_app::core::{apply_render_event, App};
use burin_tui_engine::RenderEvent;
use burin_tui_state::AgentStatus;
use serde_json::json;

fn agent_event(params: serde_json::Value) -> RenderEvent {
    RenderEvent::Notification {
        method: burin_tui_protocol::method::HARN_AGENT_EVENT.to_string(),
        params,
    }
}

fn verifier(phase: &str) -> RenderEvent {
    agent_event(json!({
        "sessionId": "s1",
        "kind": "reserved_terminal_verify",
        "phase": phase,
    }))
}

/// A turn in flight, which is the only state the running header renders in.
fn running_app(now: Instant) -> App {
    let mut app = App::new();
    app.runtime.set_status(AgentStatus::Running);
    app.runtime.set_running_started_at(now);
    app
}

fn phase(app: &App, now: Instant) -> Option<String> {
    app.runtime
        .running_header(now)
        .and_then(|header| header.phase)
}

fn last_notice(app: &App) -> String {
    format!(
        "{:?}",
        app.timeline.items().last().expect("a timeline item")
    )
}

#[test]
fn the_verify_window_labels_the_header_and_leaves_an_outcome_in_scrollback() {
    let now = Instant::now();
    let mut app = running_app(now);
    let rows_before = app.timeline.len();
    assert_eq!(
        phase(&app, now),
        None,
        "control: nothing labels the phase before the verifier starts"
    );

    apply_render_event(&mut app, &verifier("verify_started"));
    assert_eq!(
        phase(&app, now).as_deref(),
        // Sentence case: the phase is one product sentence, normalized once
        // at the setter that owns the shape (bc#8753).
        Some("Running your tests"),
        "the header must say what the turn is waiting on"
    );
    assert_eq!(
        app.timeline.len(),
        rows_before,
        "a started window is a status, not a scrollback row"
    );

    apply_render_event(&mut app, &verifier("verify_passed"));
    assert_eq!(
        phase(&app, now),
        None,
        "a finished review must not leave a stale progress label behind"
    );
    assert_eq!(app.timeline.len(), rows_before + 1);
    let notice = last_notice(&app);
    assert!(
        notice.contains("Checks passed"),
        "plain product vocabulary, not the wire kind: {notice}"
    );
    assert!(
        !notice.contains("reserved_terminal_verify"),
        "the raw kind belongs in diagnostics, not scrollback: {notice}"
    );
}

#[test]
fn a_judge_veto_says_the_agent_is_continuing_rather_than_that_it_finished() {
    // The issue names this as the case a user is most likely to read as the
    // agent looping: a veto silently causes another turn.
    let now = Instant::now();
    let mut app = running_app(now);

    apply_render_event(
        &mut app,
        &agent_event(json!({
            "sessionId": "s1",
            "kind": "judge_decision",
            "verdict": "continue",
            "source": "model",
            "nextStep": "run the failing test",
        })),
    );

    // The veto now lands as two rows with two different jobs. The product
    // sentence says what happened and is what the default transcript shows.
    // The reviewer's own wording is evidence, so it gets its own coded row and
    // appears at the audit density. Reading the last row alone would find only
    // the second one, which is why both are asserted by class here.
    let notices: Vec<&burin_tui_state::Notice> = app
        .timeline
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => Some(notice),
            _ => None,
        })
        .collect();

    let verdict = notices
        .iter()
        .find(|notice| notice.code.is_none())
        .expect("a product verdict row");
    assert!(
        verdict.text.contains("not finished yet") && verdict.text.contains("continuing"),
        "a veto must read as more work coming, not as completion: {}",
        verdict.text
    );
    assert!(
        burin_tui_state::notice_visible_at(verdict, burin_tui_state::TranscriptDensity::Standard),
        "the verdict is what the default transcript is for"
    );

    let detail = notices
        .iter()
        .find(|notice| notice.code.as_deref() == Some(burin_tui_state::BURIN_REVIEW_DETAIL_CODE))
        .expect("the reviewer's own words, on their own row");
    assert!(
        detail.text.contains("run the failing test"),
        "harn's own next step must survive somewhere: {}",
        detail.text
    );
    assert!(
        !verdict.text.contains("run the failing test"),
        "the reviewer's wording no longer runs on from the verdict: {}",
        verdict.text
    );
    assert!(
        burin_tui_state::notice_visible_at(detail, burin_tui_state::TranscriptDensity::Full)
            && !burin_tui_state::notice_visible_at(
                detail,
                burin_tui_state::TranscriptDensity::Standard
            ),
        "the reviewer's wording is audit detail, not default reading"
    );
}

#[test]
fn an_unrecognized_phase_leaves_the_header_alone_rather_than_stranding_it() {
    // Falsifier for the fail-closed decode. A future harn phase this client
    // predates must not be coerced into one of today's four: a wrong `started`
    // would strand "running your tests" on screen for the rest of the turn,
    // which is a worse version of the bug this change exists to fix.
    let now = Instant::now();
    let mut app = running_app(now);
    let rows_before = app.timeline.len();

    apply_render_event(&mut app, &verifier("verify_deferred"));

    assert_eq!(
        phase(&app, now),
        None,
        "no phase claim from an unknown phase"
    );
    assert_eq!(
        app.timeline.len(),
        rows_before,
        "and no scrollback row either"
    );
}

#[test]
fn a_deterministic_completion_check_leaves_no_trace() {
    // `judge_decision` carries both the model judge and the $0 deterministic
    // stage. Only the former makes a user wait, and this surface exists to
    // explain waiting.
    let now = Instant::now();
    let mut app = running_app(now);
    let rows_before = app.timeline.len();

    apply_render_event(
        &mut app,
        &agent_event(json!({
            "sessionId": "s1",
            "kind": "judge_decision",
            "verdict": "continue",
            "source": "deterministic",
        })),
    );

    assert_eq!(
        app.timeline.len(),
        rows_before,
        "an instantaneous structural verdict is not a window the user waited through"
    );
}
