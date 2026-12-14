//! Tool-row rendering in the transcript: one line per call, the expanded
//! gutter, folded runs, pinned peeks, and spooled results.

use super::*;

#[test]
fn a_command_waiting_for_approval_does_not_claim_to_be_running() {
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "run");
    timeline.set_tool_input_preview("t1", "git status");
    timeline.begin_tool_approval_wait("t1");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(
        rows.iter().any(|row| row.contains("Awaiting approval")),
        "{rows:?}"
    );
    assert!(
        !rows.iter().any(|row| row.contains("Running git")),
        "{rows:?}"
    );
    timeline.end_tool_approval_waits();
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert!(joined(&text).iter().any(|row| row.contains("Running git")));
}

#[test]
fn tool_calls_render_inline() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::Assistant, "running tests");
    timeline.begin_tool_call("t1", "run");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("exit 0".into()));
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(!rows.iter().any(|r| r == "tools"));
    // Success is already visible from the glyph; omit the redundant exit code.
    assert!(rows.iter().any(|r| r == "✓ Ran, 0.0s"));
}

#[test]
fn multiline_tool_result_preview_keeps_line_breaks_in_render() {
    // A multi-line result is one collapsed row by default. Expanded, the
    // numbered preview keeps separate rows (the burin#5349 falsifier).
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "look");
    timeline.set_tool_input_preview("t1", "src/main.rs");
    timeline.finish_tool_call(
        "t1",
        StateToolStatus::Ok,
        Some("1 fn main() {\n2 println!(\"hi\");\n3 }".into()),
    );
    timeline.set_tool_output_line_count("t1", 3);
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert_eq!(rows, vec!["✓ Look src/main.rs, 3 lines, 0.0s", ""]);

    let t1 = timeline.tool_call("t1").unwrap().row_key;
    assert!(timeline.set_tool_expanded(t1, true));
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(
        joined(&text),
        vec![
            "✓ Look src/main.rs, 3 lines, 0.0s",
            "  │ 1 fn main() {",
            "  │ 2 println!(\"hi\");",
            "  │ 3 }",
            "",
        ]
    );
}

#[test]
fn exploration_and_routine_work_coalesce_into_one_activity_line() {
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "bundle");
    timeline.set_tool_input_preview("t1", "2 ops");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("bundled".into()));
    timeline.begin_tool_call("t2", "look");
    timeline.set_tool_input_preview("t2", "Package.swift");
    timeline.finish_tool_call(
        "t2",
        StateToolStatus::Ok,
        Some("1 import Foundation\n2 import SwiftUI".into()),
    );
    timeline.begin_tool_call("t3", "run");
    timeline.finish_tool_call("t3", StateToolStatus::Ok, Some("exit 0".into()));

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert_eq!(
        rows,
        vec!["✓ Worked 2 ops, look Package.swift, run exit 0", "",]
    );
}

#[test]
fn failed_read_tools_do_not_coalesce_away_error_text() {
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("ok1", "look");
    timeline.set_tool_input_preview("ok1", "a.rs");
    timeline.finish_tool_call("ok1", StateToolStatus::Ok, Some("1 ok".into()));
    timeline.begin_tool_call("err", "look");
    timeline.set_tool_input_preview("err", "missing.rs");
    timeline.finish_tool_call(
        "err",
        StateToolStatus::Error,
        Some("Error: file not found".into()),
    );
    timeline.begin_tool_call("ok2", "look");
    timeline.set_tool_input_preview("ok2", "b.rs");
    timeline.finish_tool_call("ok2", StateToolStatus::Ok, Some("1 ok".into()));

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert_eq!(
        rows,
        vec![
            "✓ Look a.rs, 1 ok, 0.0s",
            "",
            // An unknown tool has no verb table entry, so its failed form is
            // built from the humanized name and still cannot claim it acted.
            "✕ Look failed missing.rs, Error: file not found, 0.0s",
            "",
            "✓ Look b.rs, 1 ok, 0.0s",
            "",
        ]
    );
}

#[test]
fn evicted_read_tools_do_not_coalesce_away_eviction_notice() {
    // Cap 0 drops every resident preview immediately, leaving the
    // eviction notice as the only compact summary signal.
    let mut timeline = TimelineStore::with_tool_result_resident_cap_bytes(0);
    timeline.begin_tool_call("e1", "look");
    timeline.set_tool_input_preview("e1", "a.rs");
    timeline.finish_tool_call("e1", StateToolStatus::Ok, Some("preview-one".into()));
    timeline.begin_tool_call("e2", "look");
    timeline.set_tool_input_preview("e2", "b.rs");
    timeline.finish_tool_call("e2", StateToolStatus::Ok, Some("preview-two".into()));
    assert!(timeline.tool_call("e1").unwrap().output_preview_evicted);
    assert!(timeline.tool_call("e2").unwrap().output_preview_evicted);

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert_eq!(
        rows,
        vec![
            "✓ Look a.rs, result evicted from resident cache, 0.0s",
            "",
            "✓ Look b.rs, result evicted from resident cache, 0.0s",
            "",
        ]
    );
}

#[test]
fn verbose_tool_calls_render_detail_block_for_plain_outputs() {
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "run");
    timeline.set_tool_input_preview("t1", "cargo test");
    timeline.finish_tool_call(
        "t1",
        StateToolStatus::Ok,
        Some(
            "exit 0
3 passed"
                .into(),
        ),
    );
    let cache = TranscriptCache::new();
    let config = cfg().with_density(TranscriptDensity::Full);
    let (text, _, _) = transcript_text(
        &timeline,
        DEFAULT_VISIBLE_TURNS,
        &cache,
        &config,
        TEST_WIDTH,
    );
    let rows = joined(&text);
    assert_eq!(
        rows,
        vec![
            "✓ Ran cargo test, 3 passed, 0.0s",
            "  │ exit 0",
            "  │ 3 passed",
            ""
        ]
    );
}

#[test]
fn expanded_tool_call_renders_verbose_without_global_verbose() {
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "run");
    timeline.set_tool_input_preview("t1", "cargo test");
    timeline.finish_tool_call(
        "t1",
        StateToolStatus::Ok,
        Some(
            "exit 0
3 passed"
                .into(),
        ),
    );

    let cache = TranscriptCache::new();
    let (compact_text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let compact_rows = joined(&compact_text);
    assert_eq!(compact_rows, vec!["✓ Ran cargo test, 3 passed, 0.0s", ""]);

    let t1 = timeline.tool_call("t1").unwrap().row_key;
    assert!(timeline.set_tool_expanded(t1, true));
    let cache = TranscriptCache::new();
    let (expanded_text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let expanded_rows = joined(&expanded_text);
    assert_eq!(
        expanded_rows,
        vec![
            "✓ Ran cargo test, 3 passed, 0.0s",
            "  │ exit 0",
            "  │ 3 passed",
            ""
        ]
    );
}

#[test]
fn compact_edit_row_prefers_path_over_generic_edited_result() {
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "edit");
    timeline.set_tool_input_preview("t1", "src/lib.rs, exact_patch");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("Edited".into()));

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);

    assert_eq!(
        joined(&text),
        vec!["✓ Edited src/lib.rs, exact_patch, 0.0s", ""]
    );
}

/// A pinned `/peek` renders the full diff inline and the pin survives an
/// unrelated re-render of the transcript (the residual #2231 behavior).
#[test]
fn peeked_tool_call_renders_full_diff_and_persists_across_rerender() {
    // A diff longer than the verbose-preview cap (20) but under the peek cap.
    let mut diff = String::from("--- a/src/lib.rs\n+++ b/src/lib.rs\n");
    for n in 0..40 {
        diff.push_str(&format!("+    line {n}\n"));
    }
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "edit");
    timeline.set_tool_input_preview("t1", "src/lib.rs");
    timeline.set_tool_detail_preview("t1", &diff);
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("Edited src/lib.rs".into()));

    // Before pinning, the edit is one row that counts its diff.
    let cache = TranscriptCache::new();
    let (before, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let before_rows = joined(&before);
    assert_eq!(
        before_rows,
        vec!["✓ Edited src/lib.rs, +40 \u{2212}0, 0.0s", ""]
    );

    // Pin the peek: the full diff is now rendered inline (no clip note).
    let t1 = timeline.tool_call("t1").unwrap().row_key;
    assert!(timeline.set_tool_peeked(t1, true));
    let cache = TranscriptCache::new();
    let (peeked, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let peeked_rows = joined(&peeked);
    assert!(peeked_rows.iter().any(|r| r == "  │ +    line 0"));
    assert!(peeked_rows.iter().any(|r| r == "  │ +    line 39"));
    assert!(!peeked_rows.iter().any(|r| r.contains("more lines")));

    // The pin survives a later, unrelated tool call (a re-render).
    timeline.begin_tool_call("t2", "read");
    timeline.finish_tool_call("t2", StateToolStatus::Ok, Some("src/main.rs".into()));
    assert!(timeline.tool_call("t1").unwrap().peeked);
    let cache = TranscriptCache::new();
    let (still, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert!(joined(&still).iter().any(|r| r == "  │ +    line 39"));
}

/// A pinned peek over the peek cap points the user at `/peek open`.
#[test]
fn peeked_tool_call_over_cap_offers_pager_handoff() {
    let mut diff = String::from("--- a/x\n+++ b/x\n");
    for n in 0..300 {
        diff.push_str(&format!("+    line {n}\n"));
    }
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "edit");
    timeline.set_tool_detail_preview("t1", &diff);
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("Edited x".into()));
    let t1 = timeline.tool_call("t1").unwrap().row_key;
    assert!(timeline.set_tool_peeked(t1, true));

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert!(joined(&text)
        .iter()
        .any(|r| r == "  │ … 103 more lines — /peek open shows the full diff"));
}

#[test]
fn spooled_tool_call_renders_verbose_path() {
    let mut timeline = TimelineStore::new();
    timeline.begin_tool_call("t1", "run");
    timeline.finish_tool_call(
        "t1",
        StateToolStatus::Ok,
        Some("large output spooled".into()),
    );
    timeline.set_tool_output_spool(
        "t1",
        burin_tui_state::ToolResultSpool {
            path: ".burin/tool-results/t1.txt".into(),
            byte_len: 2048,
            line_count: 8,
        },
    );

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(joined(&text), vec!["✓ Ran large output spooled, 0.0s", ""]);

    let t1 = timeline.tool_call("t1").unwrap().row_key;
    assert!(timeline.set_tool_expanded(t1, true));
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    let named = rows
        .iter()
        .filter(|r| r.contains(".burin/tool-results/t1.txt"))
        .count();
    assert_eq!(named, 1, "the spool path is named once: {rows:?}");
    assert!(rows
        .iter()
        .any(|r| r == "  full output: .burin/tool-results/t1.txt (8 lines, 2.0 KiB)"));
}

#[test]
fn evicted_tool_result_keeps_summary_and_spool_link() {
    let mut timeline = TimelineStore::with_tool_result_resident_cap_bytes(0);
    timeline.begin_tool_call("t1", "run");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("large output".into()));
    timeline.set_tool_output_spool(
        "t1",
        burin_tui_state::ToolResultSpool {
            path: ".burin/tool-results/t1.txt".into(),
            byte_len: 2048,
            line_count: 8,
        },
    );
    timeline.begin_tool_call("t2", "read");
    timeline.finish_tool_call("t2", StateToolStatus::Ok, Some("small output".into()));
    let t1 = timeline.tool_call("t1").unwrap().row_key;
    assert!(timeline.set_tool_expanded(t1, true));

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(rows
        .iter()
        .any(|r| r == "  full output: .burin/tool-results/t1.txt (8 lines, 2.0 KiB)"));
    assert!(rows
        .iter()
        .any(|r| r == "✓ Read result evicted from resident cache, 0.0s"));
}
