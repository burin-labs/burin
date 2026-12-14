use super::*;
use burin_tui_engine::RenderEvent;
use burin_tui_protocol::HarnSessionRecapSnapshot;
use burin_tui_render::{transcript_text, RenderConfig, TranscriptCache};
use burin_tui_state::MessageRole;
use serde_json::json;

fn assert_eight_line_row(app: &App) {
    let entry = app.timeline.tool_call("look-1").expect("native Look row");
    assert!(entry.output_preview.as_ref().unwrap().lines().count() <= 4);
    for width in [80, 120] {
        let (text, _, _) = transcript_text(
            &app.timeline,
            usize::MAX,
            &TranscriptCache::new(),
            &RenderConfig::default(),
            width,
        );
        let rows = text
            .lines
            .iter()
            .map(|line| {
                line.spans
                    .iter()
                    .map(|span| span.content.as_ref())
                    .collect::<String>()
            })
            .collect::<Vec<_>>();
        assert!(
            rows.iter().any(|row| row.contains("billing.py, 8 lines")),
            "{rows:?}"
        );
        assert!(!rows.iter().any(|row| row.contains("4 lines")), "{rows:?}");
    }
}

#[test]
fn full_read_extent_survives_live_preview_truncation_and_session_restore() {
    let numbered = (1..=8)
        .map(|line| format!("{line}\tline {line}"))
        .collect::<Vec<_>>()
        .join("\n");
    for framed in [false, true] {
        let output = json!({
            "schema": "harn.agent_tool_handler_result.v2", "ok": true,
            "outcome": "ok", "data": {"dispatch_status": "completed"},
            "text": if framed {
                format!("[result of look]\nContent hash: example\n{numbered}\n[end of look result]")
            } else { numbered.clone() }
        });
        for spool_threshold in [usize::MAX, 1] {
            let root = canonical_tempdir().unwrap();
            let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
            app.tool_result_spool_threshold_bytes = spool_threshold;
            app.timeline
                .append_message(MessageRole::User, "Read billing.py");
            apply_render_event(
                &mut app,
                &RenderEvent::ToolCallUpdate {
                    session_id: "s1".into(),
                    tool_call_id: "look-1".into(),
                    tool_name: Some("look".into()),
                    status: "completed".into(),
                    raw_input: Some(json!({"file": "billing.py"})),
                    raw_output: Some(output.clone()),
                    error_category: None,
                    mutation_status: None,
                },
            );
            assert_eight_line_row(&app);
            assert_eq!(
                app.timeline
                    .tool_call("look-1")
                    .unwrap()
                    .output_spool
                    .is_some(),
                spool_threshold == 1
            );

            let recap: HarnSessionRecapSnapshot = serde_json::from_value(json!({
            "schemaVersion": 1, "sessionId": "s1", "query": {"sessionId": "s1"},
            "cursor": {"lastEventId": 2},
            "coverage": {"scanned": 2, "matched": 2, "pending": 0, "unassigned": 0, "truncated": false},
            "source": {"firstEventId": 1, "lastEventId": 2, "events": []},
            "contentHash": "sha256:content", "projectionHash": "sha256:projection",
            "turns": [{"turnId": "turn-1", "runId": "run-1", "state": "complete",
                "prompts": [{"text": "Read billing.py", "sourceEventId": 1}],
                "iterations": [{"iteration": 1, "state": "complete", "assistantText": [],
                    "tools": [{"toolCallId": "look-1", "toolName": "look", "state": "completed",
                        "callObserved": true, "resultObserved": true,
                        "input": {"file": "billing.py"}, "output": output, "sourceEventIds": [1, 2]}],
                    "plans": [], "progress": [], "sourceEventIds": [1, 2]}],
                "sourceEventIds": [1, 2]}], "extensions": {}
        })).unwrap();
            app.timeline.replace_from_session_recap(
                &recap,
                crate::core::actions::session_recap_tool_presentation,
            );
            assert_eight_line_row(&app);
        }
    }
}
