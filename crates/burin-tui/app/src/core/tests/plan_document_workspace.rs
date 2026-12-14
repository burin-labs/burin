use super::super::actions::{apply_action, Action};
use super::super::{apply_render_event, App, PlanWorkspaceTab};
use burin_tui_engine::{ChannelTransport, RenderEvent};
use burin_tui_render::Composer;
use serde_json::{json, Value};

fn fixture_document() -> Value {
    let frames: Value = serde_json::from_str(include_str!(
        "../../../../protocol/tests/fixtures/session_update_plan_extension.json"
    ))
    .expect("fixture");
    frames[0]["params"]["update"]["harnPlanDocument"].clone()
}

fn app_with_workspace() -> App {
    let mut app = App::new();
    app.session_id = Some("session-1".to_string());
    app.record_plan_document("session-1", Some(&fixture_document()));
    app
}

#[test]
fn navigating_the_plan_does_not_create_a_false_unsaved_revision() {
    let (transport, _requests) = ChannelTransport::for_test();
    let mut app = app_with_workspace();

    apply_action(
        &mut app,
        &transport,
        Action::PlanEdit(super::super::actions::EditOp::Left),
    )
    .expect("navigate plan");
    assert!(!app.plan_workspace.as_ref().expect("workspace").dirty);

    apply_action(&mut app, &transport, Action::PlanInsert('!')).expect("edit plan");
    assert!(app.plan_workspace.as_ref().expect("workspace").dirty);
}

#[cfg(unix)]
#[test]
fn plan_round_trips_through_the_configured_external_editor() {
    let _guard = super::EnvGuard::new(&["EDITOR", "VISUAL"]);
    let dir = crate::core::tests::canonical_tempdir().expect("tempdir");
    let editor = dir.path().join("plan-editor.sh");
    burin_tui_util::test_exec::publish_shell_stub(
        &editor,
        "printf '\\nExternal constraint.\\n' >> \"$1\"\n",
    );
    std::env::remove_var("VISUAL");
    std::env::set_var("EDITOR", &editor);

    let (transport, _requests) = ChannelTransport::for_test();
    let mut app = app_with_workspace();
    apply_action(&mut app, &transport, Action::PlanLaunchEditor).expect("external editor");
    let workspace = app.plan_workspace.as_ref().expect("workspace");
    assert!(workspace.editor.text().contains("External constraint."));
    assert!(workspace.dirty);
}

#[test]
fn saving_plan_edit_sends_expected_revision_and_preserves_draft_on_conflict() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = app_with_workspace();
    let workspace = app.plan_workspace.as_mut().expect("workspace");
    workspace.editor.insert_str("\nNew local constraint.");
    workspace.mark_edited();
    let draft = workspace.editor.text();

    apply_action(&mut app, &transport, Action::PlanSave).expect("save request");
    let frame = requests.try_recv().expect("mutation request");
    assert_eq!(frame["method"], "session/plan_document/mutate");
    assert_eq!(
        frame["params"]["expectedRevisionId"],
        "plan_revision_51300d55da384fde"
    );
    assert_eq!(frame["params"]["mutation"]["kind"], "edit");
    assert!(frame["params"]["mutation"]["markdown"]
        .as_str()
        .expect("markdown")
        .contains("New local constraint"));

    apply_render_event(
        &mut app,
        &RenderEvent::Error {
            id: frame["id"].clone(),
            code: -32009,
            message: "collaborative plan revision conflict".to_string(),
            data: Some(json!({
                "schemaVersion": "harn.plan_document_conflict.v1",
                "documentId": "plan_document_835c9eaf0b1e",
                "expectedRevisionId": "plan_revision_51300d55da384fde",
                "currentRevisionId": "revision-newer"
            })),
        },
    );
    let workspace = app.plan_workspace.as_ref().expect("workspace");
    assert_eq!(workspace.editor.text(), draft);
    assert!(workspace.dirty);
    assert!(workspace.remote_changed_while_editing);
    assert!(app
        .ui
        .notice()
        .expect("conflict notice")
        .text
        .contains("revision-newer"));
    assert!(app
        .ui
        .notice()
        .expect("recovery notice")
        .text
        .contains("/session resume session-1"));
}

#[test]
fn delayed_mutation_success_cannot_replace_a_newer_canonical_revision() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = app_with_workspace();
    let workspace = app.plan_workspace.as_mut().expect("workspace");
    workspace.editor.insert_str("\nLocal draft.");
    workspace.mark_edited();

    apply_action(&mut app, &transport, Action::PlanSave).expect("save request");
    let frame = requests.try_recv().expect("mutation request");

    let mut newer_document = fixture_document();
    newer_document["current_revision"]["revision_id"] = json!("revision-newer");
    newer_document["current_revision"]["markdown"] = json!("# Newer canonical plan");
    apply_render_event(
        &mut app,
        &RenderEvent::Plan {
            session_id: "session-1".to_string(),
            plan: json!([]),
            document: Some(newer_document),
        },
    );

    let mut delayed_document = fixture_document();
    delayed_document["current_revision"]["revision_id"] = json!("revision-from-delayed-save");
    delayed_document["current_revision"]["markdown"] = json!("# Delayed save result");
    apply_render_event(
        &mut app,
        &RenderEvent::Response {
            id: frame["id"].clone(),
            result: json!({"planDocument": delayed_document}),
        },
    );

    let workspace = app.plan_workspace.as_ref().expect("workspace");
    assert_eq!(
        workspace.document.current_revision.revision_id,
        "revision-newer"
    );
    assert!(workspace.dirty, "the local draft must remain recoverable");
    assert!(app
        .ui
        .notice()
        .expect("stale response notice")
        .text
        .contains("Ignored a stale plan mutation response"));
}

#[test]
fn replayed_plan_events_reconstruct_latest_revision_and_unresolved_comments() {
    let mut app = App::new();
    app.session_id = Some("session-1".to_string());

    let mut first = fixture_document();
    first["comments"] = json!([{
        "comment_id": "comment-open",
        "anchor": {"step_id": "step-2", "quoted_text": "Verify fixtures."},
        "body": "Prove replay.",
        "state": "open",
        "author": {"id": "reviewer"},
        "created_at": "2026-01-01T00:01:00Z",
        "updated_at": "2026-01-01T00:01:00Z"
    }]);
    apply_render_event(
        &mut app,
        &RenderEvent::Plan {
            session_id: "session-1".to_string(),
            plan: json!([]),
            document: Some(first),
        },
    );

    let mut latest = fixture_document();
    latest["current_revision"]["revision_id"] = json!("revision-latest");
    latest["comments"] = json!([{
        "comment_id": "comment-open",
        "anchor": {"step_id": "step-2", "quoted_text": "Verify fixtures."},
        "body": "Prove replay and recovery.",
        "state": "reopened",
        "author": {"id": "reviewer"},
        "created_at": "2026-01-01T00:01:00Z",
        "updated_at": "2026-01-01T00:03:00Z"
    }]);
    apply_render_event(
        &mut app,
        &RenderEvent::Plan {
            session_id: "session-1".to_string(),
            plan: json!([]),
            document: Some(latest),
        },
    );

    let workspace = app.plan_workspace.as_ref().expect("replayed workspace");
    assert_eq!(
        workspace.document.current_revision.revision_id,
        "revision-latest"
    );
    assert_eq!(
        workspace
            .document
            .unresolved_comments()
            .map(|comment| comment.comment_id.as_str())
            .collect::<Vec<_>>(),
        vec!["comment-open"]
    );
}

#[test]
fn adding_comment_sends_stable_anchor_against_canonical_revision() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = app_with_workspace();
    let workspace = app.plan_workspace.as_mut().expect("workspace");
    workspace.tab = PlanWorkspaceTab::Comments;
    for _ in 0..5 {
        workspace.editor.move_up();
    }
    let mut draft = Composer::new();
    draft.set_text("Require a replay assertion.");
    workspace.comment_draft = Some(draft);

    apply_action(&mut app, &transport, Action::PlanSubmitComment).expect("comment request");
    let frame = requests.try_recv().expect("mutation request");
    assert_eq!(frame["params"]["mutation"]["kind"], "add_comment");
    assert_eq!(frame["params"]["mutation"]["anchor"]["step_id"], "step-2");
    assert_eq!(
        frame["params"]["mutation"]["anchor"]["quoted_text"],
        "- [pending] Verify fixtures."
    );
    assert!(
        frame["params"]["mutation"]["anchor"]["range"]["end"]
            .as_u64()
            .expect("range end")
            > frame["params"]["mutation"]["anchor"]["range"]["start"]
                .as_u64()
                .expect("range start")
    );
}

#[test]
fn resolution_receipt_replays_and_resolved_comment_can_be_reopened() {
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut document = fixture_document();
    document["comments"] = json!([{
        "comment_id": "comment-1",
        "anchor": {"step_id": "step-2", "quoted_text": "Verify fixtures."},
        "body": "Prove replay.",
        "state": "resolved",
        "author": {"id": "reviewer"},
        "created_at": "2026-01-01T00:01:00Z",
        "updated_at": "2026-01-01T00:02:00Z"
    }]);
    document["resolution_receipts"] = json!([{
        "receipt_id": "receipt-1",
        "comment_id": "comment-1",
        "input_revision_id": "revision-before",
        "output_revision_id": "plan_revision_51300d55da384fde",
        "agent_run_id": "run-1",
        "event_id": "event-resolve",
        "created_at": "2026-01-01T00:02:00Z"
    }]);
    let mut app = App::new();
    app.session_id = Some("session-1".to_string());
    app.record_plan_document("session-1", Some(&document));
    assert_eq!(
        app.plan_workspace
            .as_ref()
            .expect("workspace")
            .document
            .resolution_receipts[0]
            .agent_run_id,
        "run-1"
    );

    apply_action(&mut app, &transport, Action::PlanReopenComment).expect("reopen request");
    let frame = requests.try_recv().expect("mutation request");
    assert_eq!(
        frame["params"]["mutation"],
        json!({
            "kind": "change_comment_state",
            "commentId": "comment-1",
            "state": "reopened"
        })
    );
}
