//! Project the permission owner's operation into the approval card.

use super::super::actions::approval_request_from_params;
use super::permission_params;
use burin_tui_render::ApprovalExecutionContext;
use serde_json::json;

#[test]
fn approval_request_keeps_every_batch_operation() {
    let params = permission_params(
        "batch-command",
        "batch-run",
        "run",
        json!({"commands": ["git status", {"argv": ["rm", "file with spaces"]}]}),
    );
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert_eq!(request.action_summary, "git status\nrm 'file with spaces'");
}

#[test]
fn approval_request_keeps_the_complete_prepared_command_and_execution_context() {
    let command = format!("printf '%s' {}", "a".repeat(180));
    let cwd = "/work/project/linked lane";
    let params = permission_params(
        "prepared-command",
        "prepared-run",
        "run",
        json!({ "command": command, "cwd": cwd }),
    );
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert_eq!(request.action_summary, command);
    assert_eq!(
        request.execution_context,
        vec![ApprovalExecutionContext::WorkingDirectory(cwd.into())]
    );
}

#[test]
fn approval_execution_context_preserves_newlines_as_one_typed_value() {
    let cwd = "/work/a\nWorking directory: /safe";
    let refusal = "missing input\nWorking directory: /pretend";
    let params = permission_params(
        "context-spoof",
        "run",
        "run",
        json!({"command":"echo ok", "cwd":cwd, "commands":[{"command":"echo child", "cwd":cwd}], "refusal":refusal}),
    );
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert!(request.detail.is_none());
    assert_eq!(
        request.execution_context,
        vec![
            ApprovalExecutionContext::WorkingDirectory(cwd.into()),
            ApprovalExecutionContext::CommandDirectory {
                index: 1,
                path: cwd.into()
            },
            ApprovalExecutionContext::Refusal(refusal.into()),
        ]
    );
}

#[test]
fn approval_request_decodes_tool_call_title_tool_name() {
    let params = permission_params(
        "hitl_approval_s1_3",
        "t1",
        "run",
        json!({ "command": "cargo build" }),
    );
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert_eq!(request.request_id, "hitl_approval_s1_3");
    assert_eq!(request.tool_name, "run");
    assert!(request.action_summary.contains("cargo build"));
    assert_eq!(request.options.len(), 3);
    assert_eq!(request.options[0].id, "allow-once-token");
    assert_eq!(request.options[1].id, "allow-session-token");
    assert!(request.options[1].remember);
}

#[test]
fn approval_request_decodes_title_tool_name() {
    let params = permission_params(
        "hitl_approval_s1_3",
        "t1",
        "write",
        json!({ "path": "src/lib.rs" }),
    );
    let request = approval_request_from_params(&params).expect("valid permission request");
    assert_eq!(request.request_id, "hitl_approval_s1_3");
    assert_eq!(request.tool_name, "write");
    assert!(request.action_summary.contains("src/lib.rs"));
    assert_eq!(request.options.len(), 3);
}

#[test]
fn overwrite_updates_keep_the_prewrite_diff_and_revert_contents() {
    use super::super::actions::{
        approval_request_from_params_with_reader, record_permission_preview_on_tool_call,
    };
    use burin_tui_protocol::{decode_permission_request, DecodedPermissionRequest};

    for (tool, old, extent) in [
        ("edit", "old\n", "+1 −1"),
        ("write", "old\n", "+1 −1"),
        ("write", "", "+1 −0"),
    ] {
        let input =
            json!({"path":"README.md", "action":"create", "overwrite":true, "content":"new\n"});
        let mut app = super::App::new();
        super::apply_render_event(&mut app, &overwrite_event(tool, &input, false));
        let params = permission_params("overwrite", "overwrite", tool, input.clone());
        let request = approval_request_from_params_with_reader(&params, |_| Some(old.into()))
            .expect("prewrite approval preview");
        let DecodedPermissionRequest::Valid(fields) = decode_permission_request(&params) else {
            panic!("valid permission fixture");
        };
        record_permission_preview_on_tool_call(&mut app, &fields, &request);

        super::apply_render_event(&mut app, &overwrite_event(tool, &input, true));
        let detail = app
            .timeline
            .tool_call("overwrite")
            .unwrap()
            .detail_preview
            .as_ref()
            .unwrap();
        assert!(
            detail.contains("--- a/README.md"),
            "original file identity was lost: {detail}"
        );
        if !old.is_empty() {
            assert!(detail.contains("-old"), "old contents were lost: {detail}");
        }
        assert!(
            detail.contains("+new"),
            "replacement contents were lost: {detail}"
        );
        assert_eq!(app.overlay_data.review.staged_file_count(), 1);
        app.overlay_data.review.toggle_focused_hunk();
        let reverted = app
            .overlay_data
            .review
            .patch_for_path(
                "README.md",
                Some("new\n"),
                super::super::overlay_data::ReviewPatchDirection::RevertDiscarded,
            )
            .expect("revert projection");
        assert_eq!(reverted.content, old);
        assert!(
            !reverted.delete_file,
            "an overwrite must not become a file deletion"
        );

        for width in [80, 120] {
            let mut terminal =
                ratatui::Terminal::new(ratatui::backend::TestBackend::new(width, 24)).unwrap();
            let config = burin_tui_render::RenderConfig::default();
            terminal
                .draw(|frame| {
                    let _ = crate::view::draw(frame, &app.view(), &config);
                })
                .unwrap();
            let screen = terminal.backend().to_string();
            assert!(screen.contains("README.md"), "{screen}");
            assert!(screen.contains(extent), "{tool} at {width}: {screen}");
        }
    }
}

#[test]
fn overwrite_without_a_baseline_does_not_invent_a_creation_diff() {
    for tool in ["edit", "write"] {
        let input =
            json!({"path":"README.md", "action":"create", "overwrite":true, "content":"new\n"});
        let mut app = super::App::new();
        super::apply_render_event(&mut app, &overwrite_event(tool, &input, false));
        super::apply_render_event(&mut app, &overwrite_event(tool, &input, true));
        assert!(
            app.timeline
                .tool_call("overwrite")
                .unwrap()
                .detail_preview
                .is_none(),
            "{tool}"
        );
        assert_eq!(
            app.overlay_data.review.staged_file_count(),
            0,
            "unknown contents cannot support reverting a file"
        );
    }

    let input = json!({"path":"README.md", "action":"create", "content":"new\n"});
    let mut app = super::App::new();
    super::apply_render_event(&mut app, &overwrite_event("edit", &input, false));
    super::apply_render_event(&mut app, &overwrite_event("edit", &input, true));
    assert_eq!(
        app.overlay_data.review.staged_file_count(),
        1,
        "a non-overwriting create has a known empty baseline"
    );
    assert!(app
        .timeline
        .tool_call("overwrite")
        .unwrap()
        .detail_preview
        .as_ref()
        .unwrap()
        .contains("+new"));
}

fn overwrite_event(
    tool: &str,
    input: &serde_json::Value,
    completed: bool,
) -> burin_tui_engine::RenderEvent {
    use burin_tui_engine::RenderEvent;
    if completed {
        RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "overwrite".into(),
            tool_name: Some(tool.into()),
            status: "completed".into(),
            raw_input: Some(input.clone()),
            raw_output: Some(json!("Replaced README.md")),
            error_category: None,
            mutation_status: Some(burin_tui_protocol::ToolMutationStatus::Applied),
        }
    } else {
        RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "overwrite".into(),
            tool_name: tool.into(),
            raw_input: Some(input.clone()),
        }
    }
}
