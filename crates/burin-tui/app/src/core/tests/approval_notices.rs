//! What an approval decision leaves behind, and what it must not.
//!
//! Split out of `approvals.rs`, which reached the 1500-line Rust cap. The
//! cases here are about the residue of a decision — which rows survive in
//! scrollback and how the decision is worded — rather than about how the
//! modal is driven.

use super::super::actions::confirm_modal;
use super::super::runtime::handle_frame;
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_render::{transcript_text, RenderConfig, TranscriptCache};
use burin_tui_render::{ApprovalRequest, ApprovalState};
use burin_tui_state::{AgentStatus, ToolAuthorization, TranscriptDensity};
use serde_json::json;

/// Notice rows currently in scrollback, in order, with their code.
fn notice_rows(app: &App) -> Vec<(String, Option<String>)> {
    app.timeline
        .items()
        .iter()
        .filter_map(|item| match &item.kind {
            burin_tui_state::TimelineKind::Notice(notice) => {
                Some((notice.text.clone(), notice.code.clone()))
            }
            _ => None,
        })
        .collect()
}

/// Park a card for `tool` against a live tool-call row, the way the runtime
/// does: harn announces the call, then asks for permission on it. Without the
/// approval wait there is no row for the decision to land on, which is a
/// different case and has its own test below.
fn park_approval_on_a_live_call(app: &mut App, call_id: &str, tool: &str, summary: &str) {
    app.timeline.begin_tool_call(call_id, tool);
    app.timeline.begin_tool_approval_wait(call_id);
    park_approval(
        app,
        ApprovalRequest::with_local_decision_options("hitl_approval_s1_1", tool, summary),
        json!(12),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
}

/// The whole transcript as text, rendered at `density` through the same
/// entry point the product draws with.
fn transcript_at(app: &App, density: TranscriptDensity) -> String {
    let config = RenderConfig::default().with_density(density);
    let (text, _elided, _links) = transcript_text(
        &app.timeline,
        usize::MAX,
        &TranscriptCache::new(),
        &config,
        80,
    );
    text.lines
        .iter()
        .map(|line| {
            line.spans
                .iter()
                .map(|span| span.content.as_ref())
                .collect::<String>()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

#[test]
fn a_grant_marks_the_row_it_authorised_and_leaves_no_scrollback_row() {
    // bc#8751. `\u{b7} Approved running a command.` sitting directly above
    // `\u{2713} Ran \u{b7} ...` says one thing twice. The duplicate row may go
    // only because the row underneath now carries the decision itself.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval_on_a_live_call(&mut app, "tc_1", "run", "ls");
    let before = notice_rows(&app).len();
    confirm_modal(&mut app, &transport).expect("confirm");

    let row = app.timeline.tool_call("tc_1").expect("the call row");
    assert_eq!(
        row.authorization,
        Some(ToolAuthorization::AskedAndApproved),
        "the authorised row must carry the decision"
    );
    // Feedback without residue: the status line says it, scrollback does not.
    assert!(app.notice_text().unwrap().contains("Approved"));
    assert_eq!(
        notice_rows(&app).len(),
        before,
        "a grant carried by the row must not also write a scrollback row: {:?}",
        notice_rows(&app)
    );
}

#[test]
fn the_authorisation_is_visible_at_the_quietest_density() {
    // This is the invariant the original approval row existed to hold: a
    // reader must never see that a tool ran and be unable to tell it from one
    // that ran unasked. It used to be held by a separate row, which `minimal`
    // folds away. It is now held by the row itself, so it survives there.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval_on_a_live_call(&mut app, "tc_1", "run", "ls");
    confirm_modal(&mut app, &transport).expect("confirm");

    let marker = "you approved this";
    for density in [
        TranscriptDensity::Minimal,
        TranscriptDensity::Standard,
        TranscriptDensity::Full,
    ] {
        let rendered = transcript_at(&app, density);
        assert!(
            rendered.contains(marker),
            "{density:?} lost the authorisation; rendered was:\n{rendered}"
        );
    }
}

#[test]
fn a_grant_with_no_row_to_mark_keeps_its_coded_scrollback_row() {
    // A client-originated card, or one whose row is already gone, stamps
    // nothing. Dropping the notice there would record the decision NOWHERE,
    // which is the failure the row-carried marker exists to avoid, not a
    // quieter transcript.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_approval_s1_1", "run", "ls"),
        json!(12),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    let before = notice_rows(&app).len();
    confirm_modal(&mut app, &transport).expect("confirm");

    let rows = notice_rows(&app);
    assert_eq!(
        rows.len(),
        before + 1,
        "decision recorded nowhere: {rows:?}"
    );
    assert_eq!(
        rows.last().unwrap().1.as_deref(),
        Some(burin_tui_state::BURIN_APPROVAL_CODE)
    );
}

#[test]
fn an_approval_notice_names_the_action_in_product_words() {
    // The wire identifier is not a sentence. `Approved run.` said a token;
    // the registry that the transcript and progress line already read owns
    // the words, and this only lowercases the opener to sit inside one.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_approval_s1_1", "run", "ls"),
        json!(12),
    );
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    confirm_modal(&mut app, &transport).expect("confirm");

    let text = app.notice_text().expect("notice").to_string();
    let phrase = burin_tui_state::activity_phrase("run");
    let mut lowered = phrase.clone();
    lowered.get_mut(0..1).unwrap().make_ascii_lowercase();
    assert!(
        text.contains(&lowered),
        "notice {text:?} does not carry the registry phrase {lowered:?}"
    );
    // Negative control: it is the phrase, not the wire name, and not the
    // phrase still capitalised mid-sentence.
    assert_eq!(text, format!("Approved {lowered}."));
    assert!(!text.contains(&format!("Approved {phrase}")));
}

#[test]
fn a_denial_keeps_its_coded_scrollback_row() {
    // A denial has no result row to imply it, because the work did not
    // happen. Nothing else would record that the decision was made.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    park_approval(
        &mut app,
        ApprovalRequest::with_local_decision_options("hitl_approval_s1_1", "run", "ls"),
        json!(12),
    );
    let deny = app
        .approval
        .as_ref()
        .expect("parked")
        .request
        .options
        .iter()
        .position(|option| option.id.contains("deny") || option.id.contains("reject"))
        .expect("a deny option is offered");
    app.approval.as_mut().unwrap().state = ApprovalState::with_selected(deny);
    app.runtime.set_status(AgentStatus::AwaitingApproval);
    let before = notice_rows(&app).len();
    confirm_modal(&mut app, &transport).expect("deny");

    let rows = notice_rows(&app);
    assert_eq!(
        rows.len(),
        before + 1,
        "a denial must keep its row: {rows:?}"
    );
    let (text, code) = rows.last().unwrap();
    assert!(text.starts_with("Denied "), "row was {text:?}");
    // Coded, so density never hides a decision nothing else records.
    assert_eq!(code.as_deref(), Some(burin_tui_state::BURIN_APPROVAL_CODE));
}

/// bc#8844 finding 1: a call allowed by a standing rule never opens an
/// approval wait, so the modal stamping path never runs for it. That is the
/// COMMON case, not the rare one: once a person says "always allow", every
/// later call takes this branch. Before the fix those rows carried no
/// authorisation at all, so the product claim was false exactly where it
/// mattered most.
///
/// Falsifier: remove either `authorize_tool_call` call in `runtime.rs` and
/// this reds at every density.
#[test]
fn a_standing_rule_marks_the_row_it_allowed() {
    // Driven through `handle_frame`, the same entry point the product uses for
    // a host permission request, because the defect was that the runtime never
    // reached the stamping call. A test that stamped the timeline itself would
    // pass with the runtime wiring deleted, which is what the first draft of
    // this case did.
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    app.session_allowed_tools.insert("run".to_string());
    app.timeline.begin_tool_call("tc_rule", "run");
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 21,
        "method": "session/request_permission",
        "params": permission_params("hitl_approval_s1_1", "tc_rule", "run", json!({"command": "ls"}))
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");
    assert!(
        !app.modal_active(),
        "a standing rule must not open a modal; that is what makes the stamp necessary"
    );
    app.timeline
        .finish_tool_call("tc_rule", burin_tui_state::ToolStatus::Ok, None);

    // Nobody was asked, so the default densities say nothing; the Full
    // (audit) density still names the rule.
    let marker = "allowed by your standing rule";
    for (density, shown) in [
        (TranscriptDensity::Minimal, false),
        (TranscriptDensity::Standard, false),
        (TranscriptDensity::Full, true),
    ] {
        let rendered = transcript_at(&app, density);
        assert_eq!(
            rendered.contains(marker),
            shown,
            "{density:?} standing-rule marker; rendered was:\n{rendered}"
        );
    }
}

/// bc#8844 finding 4: the two ids for one call. Harn announces a call as
/// `tool-call_a1b2` on the streaming channel and the row is keyed by the bare
/// provider id `call_a1b2`, which is why every other reader runs the id
/// through `tool_call_dedup_key` first. The row owner CREATES a row when it
/// does not find one, so a raw prefixed id does not fail loudly: it invents a
/// second, empty row, stamps that, and leaves the call the person is watching
/// unmarked. Absence of a row is indistinguishable from success here.
///
/// Falsifier: drop the `tool_call_dedup_key` call from
/// `decode_permission_request` and this reds twice over — two rows instead of
/// one, and no marker on the real one.
#[test]
fn a_permission_announcing_the_prefixed_id_marks_the_row_that_exists() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    app.session_allowed_tools.insert("run".to_string());
    // The row as the `ToolCall` handler keys it: normalised, no prefix.
    app.timeline.begin_tool_call("call_a1b2", "run");
    // The permission as ACP delivers it: the announcement's prefixed form.
    let frame = json!({
        "jsonrpc": "2.0",
        "id": 22,
        "method": "session/request_permission",
        "params": permission_params(
            "hitl_approval_s1_1",
            "tool-call_a1b2",
            "run",
            json!({"command": "ls"}),
        )
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &frame, &mut |_| {
        Ok(())
    })
    .expect("frame");

    assert_eq!(
        app.timeline.tool_calls().count(),
        1,
        "the prefixed id invented a phantom row: {:?}",
        app.timeline
            .tool_calls()
            .map(|entry| entry.id.clone())
            .collect::<Vec<_>>()
    );
    assert_eq!(
        app.timeline
            .tool_call("call_a1b2")
            .expect("the announced row")
            .authorization,
        Some(ToolAuthorization::StandingRule),
        "the row the person is watching was left unmarked"
    );
}

/// bc#8844 finding 2: folding is where this fact is easiest to lose. A run of
/// calls folded by name showed only the label and the count, so the marker
/// vanished at precisely the densities that fold, which are the quiet ones the
/// fact was moved onto the row to survive.
///
/// Falsifier: drop the `push_group_authorization` call from either group row
/// and this reds.
#[test]
fn a_folded_run_of_approved_calls_still_says_it_was_approved() {
    let mut app = App::new();
    for id in ["tc_a", "tc_b", "tc_c"] {
        app.timeline.begin_tool_call(id, "read");
        app.timeline
            .authorize_tool_call(id, ToolAuthorization::AskedAndApproved);
        app.timeline
            .finish_tool_call(id, burin_tui_state::ToolStatus::Ok, None);
    }

    let marker = "you approved this";
    let rendered = transcript_at(&app, TranscriptDensity::Minimal);
    assert!(
        rendered.contains(marker),
        "a folded run lost the authorisation; rendered was:\n{rendered}"
    );

    // Negative control. One call nobody was asked about means the group
    // cannot claim the whole run was approved, so it says only some were.
    let mut mixed = App::new();
    for id in ["tc_d", "tc_e"] {
        mixed.timeline.begin_tool_call(id, "read");
        mixed
            .timeline
            .authorize_tool_call(id, ToolAuthorization::AskedAndApproved);
        mixed
            .timeline
            .finish_tool_call(id, burin_tui_state::ToolStatus::Ok, None);
    }
    mixed.timeline.begin_tool_call("tc_f", "read");
    mixed
        .timeline
        .finish_tool_call("tc_f", burin_tui_state::ToolStatus::Ok, None);
    let rendered = transcript_at(&mixed, TranscriptDensity::Minimal);
    assert!(
        !rendered.contains(marker) && rendered.contains("you approved some of these"),
        "a group containing an unasked call must not claim it was approved; rendered was:\n{rendered}"
    );
}

/// bc#8844 finding 3: the `host/call` consent path grants without stamping.
///
/// The ACP permission request carries the real tool-call id, so that branch can
/// mark the row directly. `host/call` `permission.request` cannot: it answers
/// the host with a synthetic `consent_<id>` and returns, and the row is created
/// afterwards by the `ToolCall` event under the deduped provider id. Stamping
/// the synthetic id would invent a second row. So the grant is parked by tool
/// name and claimed when the row appears, keyed by the command text: the
/// consent argument is a tool identifier while the row's name is the ACP
/// title, so neither name alone matches across the two frames.
///
/// Driven end to end through `handle_frame` for both frames, because the defect
/// is that a production path does not reach the stamping call; a case that
/// parks the grant itself would pass with both insertions deleted.
///
/// Falsifier: delete either `pending_command_authorizations.insert` in the
/// `host/call` branches, or the claim in the `ToolCall` handler, and this reds.
#[test]
fn a_session_allowlist_grant_marks_the_row_that_arrives_after_it() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    let mut app = App::new();
    app.active_prompt_id = Some(5);
    // The grant "Allow for this session" records (bc#9629).
    app.remember_session_command("run", "ls -la");

    // 1. The host asks for consent. No row exists yet, which is the whole point.
    let consent = json!({
        "jsonrpc": "2.0",
        "id": 77,
        "method": "host/call",
        "params": {
            "name": "permission.request",
            "args": { "tool": "run", "command": "ls -la", "reason": "Command requires approval" }
        }
    })
    .to_string();
    handle_frame(
        &mut app,
        &transport,
        &responder,
        true,
        &consent,
        &mut |_| Ok(()),
    )
    .expect("consent frame");
    assert!(
        !app.modal_active(),
        "an allowlisted tool must not open a modal; that is what makes the stamp necessary"
    );

    // 2. The row arrives. This is where the parked grant has to land.
    let call = json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": "s1",
            "update": {
                "sessionUpdate": "tool_call",
                "toolCallId": "tc_hostcall",
                "title": "Run command",
                "kind": "execute",
                "status": "in_progress",
                "rawInput": { "command": "ls -la" }
            }
        }
    })
    .to_string();
    handle_frame(&mut app, &transport, &responder, true, &call, &mut |_| {
        Ok(())
    })
    .expect("tool call frame");
    app.timeline
        .finish_tool_call("tc_hostcall", burin_tui_state::ToolStatus::Ok, None);

    // Nobody was asked, so the default densities say nothing; the Full
    // (audit) density still names the rule.
    let marker = "allowed by your standing rule";
    for (density, shown) in [
        (TranscriptDensity::Minimal, false),
        (TranscriptDensity::Standard, false),
        (TranscriptDensity::Full, true),
    ] {
        let rendered = transcript_at(&app, density);
        assert_eq!(
            rendered.contains(marker),
            shown,
            "{density:?} host/call standing-rule marker; rendered was:\n{rendered}"
        );
    }

    // The grant is claimed once, not left to mark an unrelated later call.
    assert!(
        app.pending_command_authorizations.is_empty(),
        "the parked grant must be consumed by the row it belongs to"
    );
}
