use super::*;
use burin_tui_state::{AgentStatus, TimelineKind};

fn active_app() -> App {
    let mut app = App::new();
    app.session_id = Some("s1".into());
    app.active_prompt_id = Some(7);
    app.runtime.set_status(AgentStatus::Running);
    app
}

fn begin_edit(app: &mut App, id: &str, path: &str) {
    apply_render_event(
        app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: id.into(),
            tool_name: "edit".into(),
            raw_input: Some(json!({
                "path": path,
                "unified_diff": "@@ -1 +1 @@\n-before\n+after",
            })),
        },
    );
}

fn cancel(app: &mut App) -> String {
    let (transport, mut requests) = ChannelTransport::for_test();
    apply_action(app, &transport, Action::CancelTurn).expect("cancel active turn");
    assert_eq!(app.runtime.status(), AgentStatus::Idle);
    assert_eq!(app.active_prompt_id, None);
    assert_eq!(
        requests.try_recv().expect("cancel notification")["method"],
        json!("session/cancel"),
    );
    assert!(app
        .notice_text()
        .expect("status notice")
        .contains("cancelled"));
    app.timeline
        .iter()
        .rev()
        .find_map(|item| match &item.kind {
            TimelineKind::Notice(notice) => Some(notice.text.clone()),
            _ => None,
        })
        .expect("durable cancellation notice")
}

#[test]
fn cancellation_disclosure_keeps_completed_edits_reviewable() {
    let mut app = active_app();
    stage_review_diff(&mut app, "done", "src/completed.rs");
    let notice = cancel(&mut app);
    assert!(notice.contains("src/completed.rs"), "{notice}");
    assert!(notice.contains("Completed edit operations"), "{notice}");
    assert!(notice.contains("/review"), "{notice}");
    assert!(!notice.contains("incomplete"), "{notice}");
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);
}

#[test]
fn cancellation_disclosure_distinguishes_interrupted_edits() {
    let mut app = active_app();
    begin_edit(&mut app, "running", "src/interrupted.rs");
    let notice = cancel(&mut app);
    assert!(notice.contains("src/interrupted.rs"), "{notice}");
    assert!(
        notice.contains("may have left incomplete changes"),
        "{notice}"
    );
    assert!(!notice.contains("Completed edit operations"), "{notice}");
    assert_eq!(app.overlay_data.review.staged_file_count(), 0);
}

#[test]
fn cancellation_disclosure_does_not_promote_failed_or_aborted_edits() {
    for status in ["failed", "parse_aborted"] {
        let mut app = active_app();
        begin_edit(&mut app, "failed", "src/not-completed.rs");
        apply_render_event(
            &mut app,
            &RenderEvent::ToolCallUpdate {
                session_id: "s1".into(),
                tool_call_id: "failed".into(),
                tool_name: None,
                status: status.into(),
                raw_input: None,
                raw_output: None,
                error_category: None,
                mutation_status: None,
            },
        );
        let notice = cancel(&mut app);
        assert!(!notice.contains("not-completed.rs"), "{status}: {notice}");
        assert_eq!(app.overlay_data.review.staged_file_count(), 0);
    }
}

#[test]
fn cancellation_disclosure_preserves_read_only_cancellation() {
    let mut app = active_app();
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "read".into(),
            tool_name: "read".into(),
            raw_input: Some(json!({"path": "src/read-only.rs"})),
        },
    );
    assert_eq!(cancel(&mut app), "Turn cancelled.");
}

#[test]
fn late_cancelled_checkpoint_keeps_the_existing_cancellation_disclosure() {
    for edited in [false, true] {
        let mut app = active_app();
        if edited {
            stage_review_diff(&mut app, "done", "src/completed.rs");
        }
        let disclosure = cancel(&mut app);
        let status = app.notice_text().unwrap().to_string();
        let notices_before = app
            .timeline
            .iter()
            .filter_map(|item| match &item.kind {
                TimelineKind::Notice(notice) => Some(notice.text.clone()),
                _ => None,
            })
            .collect::<Vec<_>>();
        let terminal = json!({"kind":"user_cancelled", "owner":"user", "reason":"session/cancel"});
        apply_render_event(
            &mut app,
            &super::agent_event(
                "typed_checkpoint",
                json!({
                    "checkpoint":{"schema":"harn.agent_terminal.v1", "terminal":terminal}
                }),
            ),
        );
        assert_eq!(app.turn_acc.terminal_outcome, Some(terminal));
        assert_eq!(app.notice_text(), Some(status.as_str()), "{disclosure}");
        let notices_after = app
            .timeline
            .iter()
            .filter_map(|item| match &item.kind {
                TimelineKind::Notice(notice) => Some(notice.text.clone()),
                _ => None,
            })
            .collect::<Vec<_>>();
        assert_eq!(notices_after, notices_before);
    }
}

#[test]
fn remote_cancellation_has_one_plain_coded_acknowledgement() {
    for checkpoint_first in [false, true] {
        let mut app = active_app();
        let terminal = json!({"kind":"user_cancelled", "owner":"user", "reason":"session/cancel"});
        if checkpoint_first {
            apply_render_event(
                &mut app,
                &super::agent_event(
                    "typed_checkpoint",
                    json!({
                        "checkpoint":{"schema":"harn.agent_terminal.v1", "terminal":terminal}
                    }),
                ),
            );
        }
        assert!(apply_render_event(
            &mut app,
            &RenderEvent::Response {
                id: json!(7),
                result: json!({"_meta":{"harn":{"terminal":terminal}}}),
            }
        ));
        let notices = app
            .timeline
            .iter()
            .filter_map(|item| match &item.kind {
                TimelineKind::Notice(notice) => Some(notice),
                _ => None,
            })
            .collect::<Vec<_>>();
        assert_eq!(notices.len(), 1);
        assert_eq!(notices[0].text, "Turn cancelled.");
        assert_eq!(
            notices[0].code.as_deref(),
            Some(burin_tui_state::BURIN_TURN_CANCELLED_CODE)
        );
        assert_eq!(app.runtime.status(), AgentStatus::Idle);
        assert_eq!(app.turn_acc.terminal_outcome, Some(terminal));
    }
}

#[test]
fn cancellation_disclosure_does_not_call_an_approval_wait_a_partial_write() {
    let mut app = active_app();
    begin_edit(&mut app, "unapproved", "src/unapproved.rs");
    app.timeline.begin_tool_approval_wait("unapproved");
    assert_eq!(cancel(&mut app), "Turn cancelled.");
    assert_eq!(app.overlay_data.review.staged_file_count(), 0);
}

#[test]
fn cancellation_disclosure_does_not_reuse_previous_turn_edits() {
    let mut app = active_app();
    stage_review_diff(&mut app, "reused", "src/previous.rs");
    app.timeline.begin_turn();
    app.overlay_data.review.clear_turn();
    begin_edit(&mut app, "reused", "src/current.rs");
    let notice = cancel(&mut app);
    assert!(notice.contains("src/current.rs"), "{notice}");
    assert!(!notice.contains("src/previous.rs"), "{notice}");
    assert!(!notice.contains("Completed edit operations"), "{notice}");
}

#[test]
fn cancellation_disclosure_keeps_interrupted_reedit_uncertainty() {
    let mut app = active_app();
    stage_review_diff(&mut app, "done", "src/reedited.rs");
    begin_edit(&mut app, "running", "src/reedited.rs");
    let notice = cancel(&mut app);
    assert!(notice.contains("Completed edit operations"), "{notice}");
    assert!(
        notice.contains("may have left incomplete changes"),
        "{notice}"
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 1);
}

fn late_update(
    status: &str,
    error_category: Option<&str>,
    mutation_status: Option<burin_tui_protocol::ToolMutationStatus>,
) -> RenderEvent {
    RenderEvent::ToolCallUpdate {
        session_id: "s1".into(),
        tool_call_id: "running".into(),
        tool_name: Some("edit".into()),
        status: status.into(),
        raw_input: None,
        raw_output: None,
        error_category: error_category.map(str::to_string),
        mutation_status,
    }
}

fn row(app: &App) -> (burin_tui_state::ToolStatus, Option<String>) {
    let entry = app.timeline.tool_call("running").expect("stopped edit row");
    (entry.status, entry.output_preview.clone())
}

/// bc#10610: an edit the person stopped read `Edit failed` while its write was
/// already on disk. The interrupt now says it stopped, and Harn's typed
/// terminal update, which used to be dropped as a late frame, decides what the
/// row says it did.
#[test]
fn a_stopped_edit_reads_as_stopped_and_takes_harns_typed_outcome() {
    use burin_tui_protocol::ToolMutationStatus;
    use burin_tui_state::ToolStatus;

    let cases = [
        (
            "failed",
            Some(ToolMutationStatus::Unknown),
            ToolStatus::Interrupted,
            "stopped while running; it may already have taken effect",
            0,
        ),
        // bc#10649: an applied stopped edit is on disk, so /review shows it.
        (
            "failed",
            Some(ToolMutationStatus::Applied),
            ToolStatus::Interrupted,
            "stopped after its change was applied",
            1,
        ),
        (
            "failed",
            Some(ToolMutationStatus::NotApplied),
            ToolStatus::Interrupted,
            "stopped before it changed anything",
            0,
        ),
    ];
    for (status, mutation, expected_status, expected_preview, staged) in cases {
        let mut app = active_app();
        begin_edit(&mut app, "running", "test_calc.py");
        // The stop comes after the write and before the tool says it is done.
        let project = canonical_tempdir().unwrap();
        let file = project.path().join("test_calc.py");
        std::fs::write(&file, "before\n").unwrap();
        app.host_session_controls.start_keeping_for_review();
        app.host_session_controls.keep_for_review(
            &[project.path().to_path_buf()],
            "test_calc.py",
            false,
        );
        if staged == 1 {
            std::fs::write(&file, "after\n").unwrap();
        }
        cancel(&mut app);
        let (stopped, _) = row(&app);
        assert_eq!(stopped, ToolStatus::Interrupted);
        assert_eq!(
            burin_tui_state::action_label("edit", stopped.action_outcome()),
            "Edit stopped"
        );

        apply_render_event(
            &mut app,
            &late_update(status, Some("abandoned_at_loop_exit"), mutation),
        );
        assert_eq!(
            row(&app),
            (expected_status, Some(expected_preview.to_string())),
            "{mutation:?}"
        );
        assert_eq!(
            app.overlay_data.review.staged_file_count(),
            staged,
            "{mutation:?}"
        );
        assert_eq!(app.runtime.status(), AgentStatus::Idle);
    }

    // A call that really finished before the stop reads as done.
    let mut app = active_app();
    begin_edit(&mut app, "running", "test_calc.py");
    cancel(&mut app);
    apply_render_event(
        &mut app,
        &late_update("completed", None, Some(ToolMutationStatus::Applied)),
    );
    assert_eq!(row(&app).0, ToolStatus::Ok);
    assert_eq!(app.runtime.status(), AgentStatus::Idle);

    // A call that failed with a cause of its own before the stop reached it
    // keeps that failure; one whose update names no cause stays stopped.
    for (category, expected) in [
        (Some("schema_validation"), ToolStatus::Error),
        (Some("permission_denied"), ToolStatus::Error),
        (Some("cancelled"), ToolStatus::Interrupted),
        (None, ToolStatus::Interrupted),
    ] {
        let mut app = active_app();
        begin_edit(&mut app, "running", "test_calc.py");
        cancel(&mut app);
        apply_render_event(
            &mut app,
            &late_update("failed", category, Some(ToolMutationStatus::NotApplied)),
        );
        assert_eq!(row(&app).0, expected, "{category:?}");
    }
}

/// bc#10610: the stopped edit's post-write check asked for consent to run a
/// command 65 ms after Esc, and the card opened under "Turn cancelled." A
/// consent question from a stopped turn is refused without a card.
#[test]
fn a_consent_request_after_the_stop_is_refused_without_a_card() {
    let mut app = active_app();
    begin_edit(&mut app, "running", "test_calc.py");
    cancel(&mut app);
    let (transport, mut requests) = ChannelTransport::for_test();
    let responder = burin_tui_engine::LocalHostResponder::new();
    for (id, frame) in [
        (
            41,
            json!({
                "jsonrpc": "2.0", "id": 41, "method": "host/call",
                "params": {"name": "permission.request", "args": {
                    "tool": "run", "command": "ruff check test_calc.py",
                    "reason": "command requires approval",
                }},
            }),
        ),
        (
            42,
            json!({
                "jsonrpc": "2.0", "id": 42, "method": "session/request_permission",
                "params": {
                    "sessionId": "s1",
                    "toolCall": {"toolCallId": "late", "title": "run"},
                    "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}],
                },
            }),
        ),
    ] {
        super::super::runtime::handle_frame(
            &mut app,
            &transport,
            &responder,
            true,
            &frame.to_string(),
            &mut |_| Ok(()),
        )
        .expect("late consent frame");
        assert!(app.approval.is_none(), "no card for request {id}");
        let reply = requests
            .try_recv()
            .expect("the stopped turn's request is answered");
        assert_eq!(reply["id"], json!(id));
        assert_ne!(reply["result"]["approved"], json!(true));
        assert_ne!(reply["result"]["outcome"]["outcome"], json!("selected"));
    }
}
