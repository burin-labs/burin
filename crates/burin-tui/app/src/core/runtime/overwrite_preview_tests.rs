use super::*;
use burin_tui_engine::{ChannelTransport, LocalHostResponder};

#[test]
fn automatic_overwrite_captures_original_bytes_without_a_permission_request() {
    for original in ["original", ""] {
        let project = tempfile::tempdir().unwrap();
        let file = project.path().join("README.md");
        std::fs::write(&file, original).unwrap();
        let mut app = App::new_with_project_root(project.path().to_string_lossy().into_owned());
        app.active_prompt_id = Some(7);
        let (transport, _requests) = ChannelTransport::for_test();
        let responder = LocalHostResponder::new();
        let input = json!({"action":"create", "content":"replacement", "overwrite":true, "path":"README.md"});
        for (status, raw_input) in [
            ("pending", json!({"action":"create", "path":"README.md"})),
            ("in_progress", input.clone()),
        ] {
            let raw = update(status, Some(raw_input));
            handle_frame_render_request(&mut app, &transport, &responder, true, &raw).unwrap();
        }
        assert!(
            app.approval.is_none(),
            "the real Auto path has no permission dialog"
        );
        std::fs::write(&file, "replacement").unwrap();
        let raw = update("completed", Some(input));
        handle_frame_render_request(&mut app, &transport, &responder, true, &raw).unwrap();
        let detail = app
            .timeline
            .tool_call("overwrite")
            .unwrap()
            .detail_preview
            .as_ref()
            .unwrap();
        assert!(detail.contains("--- a/README.md"), "{detail}");
        assert!(!detail.contains("/dev/null"), "{detail}");
        if !original.is_empty() {
            assert!(detail.contains("-original"), "{detail}");
        }
        assert!(detail.contains("+replacement"), "{detail}");
        assert_eq!(app.overlay_data.review.staged_file_count(), 1);
        app.overlay_data.review.toggle_focused_hunk();
        let inverse = app
            .overlay_data
            .review
            .patch_for_path(
                "README.md",
                Some("replacement"),
                super::super::overlay_data::ReviewPatchDirection::RevertDiscarded,
            )
            .unwrap();
        assert_eq!(inverse.content, original);
        assert!(!inverse.delete_file);
    }
}

fn update(status: &str, input: Option<Value>) -> String {
    json!({
        "jsonrpc":"2.0", "method":"session/update",
        "params": {"sessionId":"s1", "update": {
            "sessionUpdate":"tool_call_update", "toolCallId":"overwrite",
            "title":"edit", "status":status, "rawInput":input,
            "_meta":{"harn":{"mutationStatus":"applied"}}
        }}
    })
    .to_string()
}
