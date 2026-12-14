//! Transcript rendering of tool results: what a completed tool call puts in
//! the timeline, and how a large result is spooled and redacted.

use super::*;
use crate::core::events::{finish_turn, TurnOutcome};
use burin_tui_engine::RenderEvent;
use burin_tui_state::{MessageRole, ToolStatus};
use serde_json::json;

#[test]
fn tool_call_update_in_progress_does_not_record_usage() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: None,
            status: "in_progress".into(),
            raw_input: None,
            raw_output: Some(json!({ "stdout": "running tests" })),
            error_category: None,
            mutation_status: None,
        },
    );
    let entry = app.timeline.tool_call("t1").expect("tool call");
    assert_eq!(entry.status, ToolStatus::Running);
    assert_eq!(entry.output_preview.as_deref(), Some("running tests"));
    assert_eq!(app.runtime.usage().tool_calls, 0);
}

#[test]
fn tool_call_update_in_progress_does_not_spool_large_output() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = 1;
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: Some("run".into()),
            status: "in_progress".into(),
            raw_input: None,
            raw_output: Some(json!("first line\nsecond line\nthird line")),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("t1").expect("tool call");
    assert_eq!(entry.status, ToolStatus::Running);
    assert!(entry.output_spool.is_none());
    assert!(entry
        .output_preview
        .as_deref()
        .expect("preview")
        .contains("first line"));
    assert!(!root.path().join(".burin/tool-results").exists());
    assert_eq!(app.runtime.usage().tool_calls, 0);
}

#[test]
fn tool_call_update_uses_title_for_reordered_diff_preview() {
    let mut app = App::new();
    app.tool_result_spool_threshold_bytes = usize::MAX;
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: Some("edit".into()),
            status: "completed".into(),
            raw_input: Some(json!({
                "path": "a.rs",
                "old_string": "fn a() { 1 }\n",
                "new_string": "fn a() { 2 }\n"
            })),
            raw_output: Some(json!({ "summary": "Edited a.rs" })),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("t1").expect("placeholder promoted");
    assert_eq!(entry.name, "edit");
    assert_eq!(entry.input_preview.as_deref(), Some("a.rs"));
    assert_eq!(entry.output_preview.as_deref(), Some("Edited a.rs"));
    assert!(entry
        .detail_preview
        .as_deref()
        .expect("diff")
        .contains("+fn a() { 2 }"));
}

#[test]
fn large_tool_output_is_spooled_to_project_burin_dir() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = 16;
    let output = "first line\nsecond line\nthird line";

    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(json!(output)),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("t1").expect("tool call");
    let spool = entry.output_spool.as_ref().expect("spool metadata");
    assert_eq!(spool.path, ".burin/tool-results/t1.txt");
    assert_eq!(spool.byte_len, output.len());
    assert_eq!(spool.line_count, 3);
    // The spool rides on the entry; the preview does not repeat its path.
    assert!(!entry
        .output_preview
        .as_deref()
        .expect("preview")
        .contains("full output saved to"));
    let stored = std::fs::read_to_string(root.path().join(&spool.path)).expect("spooled output");
    assert_eq!(stored, output);
}

#[test]
fn search_tool_output_row_uses_human_summary_not_raw_result_body() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = 16;
    let output = concat!(
        "lora-corpus/manual/py-test.json:7:{\"messages\":[...]}\n",
        "src/lib.rs:2:needle\n",
        "Search results were truncated after serving up to 2 match(es).\n",
        "Next steps: try a shorter exact substring.\n",
        "search_metadata: {\"status\":\"matches\"}",
    );

    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "search-1".into(),
            tool_name: Some("search".into()),
            status: "completed".into(),
            raw_input: Some(json!({ "query": "needle", "path": "src" })),
            raw_output: Some(json!(output)),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("search-1").expect("tool call");
    let preview = entry.output_preview.as_deref().expect("preview");
    assert_eq!(
        preview, "search \"needle\", 2 matches, in src, truncated",
        "preview: {preview}"
    );
    assert!(!preview.contains("lora-corpus/manual/py-test.json"));
    assert!(!preview.contains("Next steps:"));
    let spool = entry.output_spool.as_ref().expect("spool metadata");
    let stored = std::fs::read_to_string(root.path().join(&spool.path)).expect("spooled output");
    assert!(stored.contains("lora-corpus/manual/py-test.json"));
    assert!(stored.contains("Next steps:"));
}

/// The first-party search producer returns a handler envelope, not a bare
/// string. Before bc#9209 that shape skipped the search summary and the row
/// printed the model-facing body, `search_metadata:` JSON line included.
#[test]
fn enveloped_search_row_says_the_literal_fallback_in_words_not_metadata_json() {
    let mut app = App::new();
    let text = concat!(
        "Text matches for 'api(':\n",
        "scripts/check.ts:43:async function api(pathname: string, token: string): Promise<unknown> {\n",
        "scripts/check.ts:90:  return api(path, token);\n",
        "search_metadata: {\"effective_mode\":\"literal\",\"fallback_reason\":\"invalid_regex\",",
        "\"literal_fallback\":true,\"literal_status\":\"matches\",\"query\":\"api(\",",
        "\"regex_status\":\"invalid\",\"requested_mode\":\"auto\",\"status\":\"matches\"}",
    );

    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "search-env".into(),
            tool_name: Some("search".into()),
            status: "completed".into(),
            raw_input: Some(json!({ "query": "api(" })),
            raw_output: Some(json!({
                "schema": "harn.agent_tool_handler_result.v2",
                "outcome": "ok",
                "text": text,
                "data": { "status": "completed" }
            })),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("search-env").expect("tool call");
    let preview = entry.output_preview.as_deref().expect("preview");
    assert_eq!(
        preview,
        "search \"api(\", 2 matches, not a valid regex, searched as plain text"
    );
    assert!(!preview.contains("search_metadata"), "preview: {preview}");
    assert!(!preview.contains('{'), "preview: {preview}");
}

#[test]
fn failed_run_entry_reads_as_a_failure_with_the_commands_own_output() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "run-1".into(),
            tool_name: Some("run".into()),
            // The wire status is `completed`: the tool call did its job, the
            // command it ran did not.
            status: "completed".into(),
            raw_input: Some(json!({ "argv": ["make", "check"] })),
            raw_output: Some(json!({
                "schema": "harn.agent_tool_handler_result.v2",
                "outcome": "ok",
                "text": "Command failed (exit 2): make check\nerror: could not compile `burin-tui`",
                "data": {
                    "command_status": "failed",
                    "denial": null,
                    "dispatch_error": false,
                    "run_outcome": {
                        "schema": "burin.tool_run_outcome.v1",
                        "command_status": "failed",
                        "exit_code": 2,
                        "command": "make check",
                        "intent": ""
                    },
                    "test_outcome": null
                }
            })),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("run-1").expect("tool call");
    assert_eq!(
        entry.status,
        ToolStatus::Error,
        "a failed command is not a success check"
    );
    let preview = entry.output_preview.as_deref().expect("preview");
    assert!(
        !preview.contains("command_status") && !preview.contains("\"data\""),
        "the transcript never prints the protocol envelope: {preview}"
    );
    assert!(preview.starts_with("Exit 2"), "preview: {preview}");
    assert_eq!(
        entry.input_preview.as_deref(),
        Some("make check"),
        "the entry header carries the command"
    );
    assert!(
        !preview.contains("make check"),
        "the header already shows the command; the summary must not repeat it: {preview}"
    );
    assert!(
        preview.contains("error: could not compile `burin-tui`"),
        "preview: {preview}"
    );
}

#[test]
fn succeeded_run_entry_stays_a_success() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "run-ok".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: Some(json!({ "command": "pytest -q" })),
            raw_output: Some(json!({
                "schema": "harn.agent_tool_handler_result.v2",
                "outcome": "ok",
                "text": "Command succeeded (exit 0)\n12 passed",
                "data": {
                    "command_status": "succeeded",
                    "run_outcome": {
                        "schema": "burin.tool_run_outcome.v1",
                        "command_status": "succeeded",
                        "exit_code": 0,
                        "command": "pytest -q",
                        "intent": ""
                    }
                }
            })),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("run-ok").expect("tool call");
    assert_eq!(entry.status, ToolStatus::Ok);
    let preview = entry.output_preview.as_deref().expect("preview");
    assert!(preview.starts_with("Exit 0"), "preview: {preview}");
    assert!(preview.contains("12 passed"), "preview: {preview}");
}

#[test]
fn search_tool_output_keeps_started_call_query_when_update_omits_input() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: "search-1".into(),
            tool_name: "search".into(),
            raw_input: Some(json!({ "query": "needle", "path": "src" })),
        },
    );
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "search-1".into(),
            tool_name: Some("search".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(json!("src/lib.rs:2:needle")),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("search-1").expect("search call");
    assert_eq!(entry.input_preview.as_deref(), Some("needle"));
    assert_eq!(
        entry.output_preview.as_deref(),
        Some("search \"needle\", 1 match")
    );
}

#[test]
fn search_tool_output_without_input_does_not_invent_a_literal_query() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "search-1".into(),
            tool_name: Some("search".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(json!("src/lib.rs:2:needle")),
            error_category: None,
            mutation_status: None,
        },
    );

    let preview = app
        .timeline
        .tool_call("search-1")
        .and_then(|entry| entry.output_preview.as_deref())
        .expect("search preview");
    assert_eq!(preview, "search, 1 match");
    assert!(!preview.contains("\"query\""));
}

#[test]
fn tool_output_preview_preserves_numbered_look_line_breaks() {
    let mut app = App::new();
    let numbered = "1\tfn main() {\n2\t    println!(\"hi\");\n3\t}\n";
    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "look-1".into(),
            tool_name: Some("look".into()),
            status: "completed".into(),
            raw_input: Some(json!({"file": "src/main.rs"})),
            raw_output: Some(json!(numbered)),
            error_category: None,
            mutation_status: None,
        },
    );

    let preview = app
        .timeline
        .tool_call("look-1")
        .and_then(|entry| entry.output_preview.clone())
        .expect("look preview");
    assert!(
        preview.contains('\n'),
        "preview path must keep newlines: {preview:?}"
    );
    assert!(
        !preview.contains("1 fn main() {2"),
        "preview path must not glue gutters onto code: {preview:?}"
    );
    assert!(preview.contains("1 fn main() {"), "{preview:?}");
    // The gutter tab collapses to one space, but the code's own indentation is
    // signal and survives: a flush-left excerpt shows different nesting than
    // the file on disk.
    assert!(preview.contains("2     println!"), "{preview:?}");
}

#[test]
fn tool_output_preview_and_spool_redact_secrets() {
    let root = crate::core::tests::canonical_tempdir().expect("tempdir");
    let mut app = App::new_with_project_root(root.path().to_string_lossy().to_string());
    app.tool_result_spool_threshold_bytes = 16;
    let api_key = "sk-test-secret-1234567890";
    let bearer = "provider-secret-key";
    let output = format!("OPENAI_API_KEY={api_key}\nAuthorization: Bearer {bearer}\nsafe=value\n");

    apply_render_event(
        &mut app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: "t1".into(),
            tool_name: Some("run".into()),
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(json!(output)),
            error_category: None,
            mutation_status: None,
        },
    );

    let entry = app.timeline.tool_call("t1").expect("tool call");
    let preview = entry.output_preview.as_deref().expect("preview");
    assert!(preview.contains("OPENAI_API_KEY=[redacted]"), "{preview}");
    // burin#5349: compact previews keep real line breaks so multi-line tool
    // output stays readable; redaction must still hold across those lines.
    assert!(preview.contains('\n'), "{preview}");
    assert!(preview.contains("safe=value"), "{preview}");
    assert!(!preview.contains(api_key), "{preview}");
    assert!(!preview.contains(bearer), "{preview}");

    let spool = entry.output_spool.as_ref().expect("spool metadata");
    let stored = std::fs::read_to_string(root.path().join(&spool.path)).expect("spooled output");
    assert!(stored.contains("OPENAI_API_KEY=[redacted]"), "{stored}");
    assert!(
        stored.contains("Authorization: Bearer [redacted]"),
        "{stored}"
    );
    assert!(stored.contains("safe=value"), "{stored}");
    assert!(!stored.contains(api_key), "{stored}");
    assert!(!stored.contains(bearer), "{stored}");
}

fn edit_call(app: &mut App, id: &str) {
    apply_render_event(
        app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: id.into(),
            tool_name: "edit".into(),
            raw_input: Some(json!({"action": "insert_after", "path": "calc.py"})),
        },
    );
}

fn finish(app: &mut App, id: &str, status: &str, raw_output: Option<serde_json::Value>) {
    apply_render_event(
        app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: id.into(),
            tool_name: Some("edit".into()),
            status: status.into(),
            raw_input: None,
            raw_output,
            error_category: Some("rejected_loop".into()),
            mutation_status: None,
        },
    );
}

/// The receipt Harn attaches to a call it batched past the running phase,
/// as recorded from a TUI session (bc#9350).
fn deferred_output() -> serde_json::Value {
    json!({
        "message": "[deferred `edit` tool call]\nThis call was NOT executed. The current response crossed from effect phase `observation` into `mutation`.",
        "dispatch_receipt": {
            "schema": "harn.agent_tool_batch_disposition.v1",
            "disposition": "deferred",
            "reason": "effect_phase_boundary",
            "phase": "mutation",
            "selected_phase": "observation",
            "tool_call_id": "tc_6",
            "tool_name": "edit",
        },
    })
}

#[test]
fn a_call_harn_deferred_leaves_no_failed_row_beside_its_applied_retry() {
    let mut app = App::new();
    edit_call(&mut app, "tc_6");
    finish(&mut app, "tc_6", "failed", Some(deferred_output()));
    edit_call(&mut app, "tc_7");
    finish(
        &mut app,
        "tc_7",
        "completed",
        Some(json!({"text": "Edited calc.py"})),
    );

    assert!(
        app.timeline.tool_call("tc_6").is_none(),
        "a call that never ran must not read as a failed edit"
    );
    assert_eq!(
        app.timeline.tool_call("tc_7").expect("retry row").status,
        ToolStatus::Ok
    );
    assert_eq!(
        app.runtime.usage().tool_calls,
        1,
        "only the call that ran counts"
    );
}

#[test]
fn an_edit_that_failed_without_a_receipt_still_reads_as_failed() {
    let mut app = App::new();
    edit_call(&mut app, "t1");
    finish(
        &mut app,
        "t1",
        "failed",
        Some(json!({"text": "old_string not found"})),
    );
    assert_eq!(
        app.timeline.tool_call("t1").expect("failed row").status,
        ToolStatus::Error
    );
}

/// A resumed session replays a background command its process launched and an
/// observer cut off by the crash, each in an earlier turn than the last. Both
/// close as interrupted on their own rows. Closing by id resolved only the
/// last turn, so an earlier call grew a second row named by its raw id while
/// its own row kept spinning (bc#9208).
#[test]
fn replayed_calls_left_open_close_on_their_own_rows() {
    let mut app = App::new();
    let replay = |app: &mut App, raw: &str| {
        apply_render_event(app, &burin_tui_engine::decode_frame(raw));
    };
    apply_render_event(
        &mut app,
        &RenderEvent::ReplayedUserMessage {
            session_id: "s1".into(),
            text: "run it in the background".into(),
            history_source_event_id: None,
        },
    );
    replay(
        &mut app,
        r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1",
            "update":{"sessionUpdate":"tool_call","toolCallId":"call_launch","title":"run",
                "rawInput":{"command":"sleep 90"}}}}"#,
    );
    replay(
        &mut app,
        r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1",
            "update":{"sessionUpdate":"tool_call_update","toolCallId":"call_launch","title":"run",
                "status":"completed","rawOutput":"Command running in background. Handle: h1",
                "_meta":{"harn":{"replayed":true,"data":{"command_status":"running",
                    "run_outcome":{"handle_id":"h1","command_status":"running"}}}}}}}"#,
    );
    apply_render_event(
        &mut app,
        &RenderEvent::ReplayedUserMessage {
            session_id: "s1".into(),
            text: "wait for it".into(),
            history_source_event_id: None,
        },
    );
    replay(
        &mut app,
        r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1",
            "update":{"sessionUpdate":"tool_call","toolCallId":"call_wait","title":"wait_command",
                "rawInput":{"handle_id":"h1"}}}}"#,
    );

    app.settle_loaded_session_replay(false);

    let rows: Vec<_> = app
        .timeline
        .tool_calls()
        .map(|entry| {
            (
                entry.name.clone(),
                entry.status,
                entry.output_preview.clone(),
            )
        })
        .collect();
    let interrupted = Some("interrupted when the previous session ended".to_string());
    assert_eq!(
        rows,
        vec![
            (
                "run".to_string(),
                ToolStatus::Interrupted,
                interrupted.clone()
            ),
            (
                "wait_command".to_string(),
                ToolStatus::Interrupted,
                interrupted
            ),
        ]
    );
    assert!(!app.background_commands.any_running());
}

/// A session switch clears the timeline that held a background command's row,
/// so the command's handle goes with it. Otherwise the frame loop keeps
/// polling a row of the session that was left (bc#9208).
#[test]
fn adopting_another_session_forgets_background_commands() {
    let mut app = App::new();
    apply_render_event(
        &mut app,
        &burin_tui_engine::decode_frame(
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1",
                "update":{"sessionUpdate":"tool_call","toolCallId":"call_launch","title":"run",
                    "rawInput":{"command":"sleep 90"}}}}"#,
        ),
    );
    apply_render_event(
        &mut app,
        &burin_tui_engine::decode_frame(
            r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1",
                "update":{"sessionUpdate":"tool_call_update","toolCallId":"call_launch",
                    "title":"run","status":"completed",
                    "rawOutput":"Command running in background. Handle: h1",
                    "_meta":{"harn":{"data":{"command_status":"running",
                        "run_outcome":{"handle_id":"h1","command_status":"running"}}}}}}}"#,
        ),
    );
    assert!(
        app.background_commands.any_running(),
        "the launch is tracked"
    );

    app.adopt_loaded_session_snapshot("s2", &json!({}));

    assert!(!app.background_commands.any_running());
}

fn finish_command(app: &mut App, id: &str, raw_output: serde_json::Value) {
    apply_render_event(
        app,
        &RenderEvent::ToolCall {
            session_id: "s1".into(),
            tool_call_id: id.into(),
            tool_name: "run".into(),
            raw_input: None,
        },
    );
    apply_render_event(
        app,
        &RenderEvent::ToolCallUpdate {
            session_id: "s1".into(),
            tool_call_id: id.into(),
            tool_name: None,
            status: "completed".into(),
            raw_input: None,
            raw_output: Some(raw_output),
            error_category: None,
            mutation_status: Some(burin_tui_protocol::ToolMutationStatus::Unknown),
        },
    );
}

fn unverified_notice_after(raw_outputs: Vec<serde_json::Value>) -> String {
    let mut app = App::new_with_project_root(".".to_string());
    app.active_prompt_id = Some(1);
    app.timeline.begin_turn();
    app.timeline.append_message(MessageRole::User, "rename it");
    for (index, raw_output) in raw_outputs.into_iter().enumerate() {
        finish_command(&mut app, &format!("run-{index}"), raw_output);
    }
    finish_turn(&mut app, TurnOutcome::Completed);
    app.notice_text().expect("an unverified notice").to_string()
}

/// A live run rewrote 7 files with one command, and the line under it read
/// "Files changed: 1" because the count came from edit-tool diffs alone.
#[test]
fn a_command_census_sets_the_files_changed_count() {
    let paths = [
        "README.md",
        "fuzzer/fuzz.py",
        "src/tomli/__init__.py",
        "src/tomli/_parser.py",
        "tests/test_data.py",
        "tests/test_error.py",
        "tomllib.md",
    ];
    let notice = unverified_notice_after(vec![json!({
        "data": {
            "command_status": "failed",
            "workspace_mutation": {"mutation_status": "applied", "changed_paths": paths},
        },
    })]);
    assert!(
        notice.starts_with("⚠ Files changed: 7; not verified."),
        "{notice}"
    );
    for path in paths {
        assert!(notice.contains(&format!("- {path}")), "{notice}");
    }
}

/// A count stops being a measurement once any command may have changed files
/// it did not list, whether its census was cut short or it took none.
#[test]
fn a_command_that_lists_only_some_changes_leaves_the_count_out() {
    let capped = json!({"data": {"workspace_mutation": {
        "mutation_status": "applied", "changed_paths": ["a.py"], "more": 4,
    }}});
    let uncounted = json!({"data": {}});
    let listed = json!({"data": {"workspace_mutation": {
        "mutation_status": "applied", "changed_paths": ["a.py"],
    }}});
    for outputs in [vec![capped], vec![listed, uncounted]] {
        let notice = unverified_notice_after(outputs);
        assert!(
            notice.starts_with("⚠ Files changed; not verified."),
            "{notice}"
        );
        assert!(notice.contains("- a.py"), "{notice}");
    }
}
