use super::*;
use crate::test_support::config as cfg;
use burin_tui_state::ToolStatus as StateToolStatus;
use burin_tui_state::TranscriptDensity;
use burin_tui_util::test_backend::terminal;
use ratatui::style::Color;

/// The transcript panel's interior width these tests lay out against. Wide
/// enough that nothing under test wraps, and a fixed number so the turn
/// separator's rule has one expected length.
const TEST_WIDTH: usize = 60;

/// The turn separator as it renders at [`TEST_WIDTH`] in the default (emoji)
/// glyph mode: `── You ` then the rule out to the full width.
fn turn_separator_row() -> String {
    format!("\u{2500}\u{2500} You {}", "\u{2500}".repeat(TEST_WIDTH - 7))
}

fn line_text(line: &Line<'_>) -> String {
    line.spans.iter().map(|s| s.content.as_ref()).collect()
}

fn joined(text: &Text<'_>) -> Vec<String> {
    text.lines
        .iter()
        .map(line_text)
        .map(unpad_duration)
        .collect()
}

/// A tool row right-aligns its duration to the panel width. Row assertions
/// compare content, so the alignment padding is read back as the ` · `
/// separator; the alignment itself is asserted in the tool-row tests.
fn unpad_duration(row: String) -> String {
    let is_tool_row = ["\u{2713}", "\u{2715}", "\u{25cc}", "\u{23f3}"]
        .iter()
        .any(|glyph| row.starts_with(glyph));
    match row.rfind("  ") {
        Some(at) if is_tool_row && !row[..at].trim_end().is_empty() => {
            let duration = row[at..].trim_start();
            if duration.contains(' ') {
                return row;
            }
            format!("{}, {duration}", row[..at].trim_end())
        }
        _ => row,
    }
}

#[test]
fn empty_transcript_is_empty_text() {
    let timeline = TimelineStore::new();
    let cache = TranscriptCache::new();
    let (text, elided, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(elided, 0);
    assert!(text.lines.is_empty());
}

#[test]
fn allowance_contact_is_a_real_email_link_without_rewriting_the_plain_notice() {
    let message =
        "Your gateway allowance is used up. Ask your gateway admin: mailto:billing@example.com";
    let mut timeline = TimelineStore::new();
    timeline.push_error_notice(message);
    timeline.push_notice("Unlinked javascript:alert(1) and file:///private/example");
    let cache = TranscriptCache::new();
    let (text, _, links) = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), 100);
    assert!(joined(&text).contains(&format!("✗ {message}")));
    assert_eq!(links.len(), 1);
    assert_eq!(links[0].url, "mailto:billing@example.com");
    let mut terminal = terminal(104, 10);
    terminal
        .draw(|frame| {
            render_transcript(
                frame,
                frame.area(),
                &timeline,
                0,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                None,
                0,
            );
        })
        .unwrap();
    let symbols: String = terminal
        .backend()
        .buffer()
        .content
        .iter()
        .map(|cell| cell.symbol())
        .collect();
    assert!(
        symbols.contains("\x1b]8;;mailto:billing@example.com\x1b\\"),
        "contact link was not painted"
    );
    assert!(!symbols.contains("\x1b]8;;javascript:"));
    assert!(!symbols.contains("\x1b]8;;file:"));
}

/// Consecutive notices sharing a code fold into one row that keeps the count.
///
/// `HARN-IDX-002` is deliberately a code the classification registry does not
/// know. An unregistered code is informational and renders, which is the
/// failure direction the registry is built around, so this exercises the fold
/// itself rather than the suppression.
#[test]
fn consecutive_same_code_notices_fold_into_one_summary_row() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "start");
    for index in 0..3 {
        timeline.push_coded_notice(
            format!("[warn] HARN-IDX-002: finding {index}"),
            "HARN-IDX-002",
        );
    }
    timeline.push_notice("an ordinary notice");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);

    assert!(
        rows.iter()
            .any(|row| row.contains("3 \u{d7} HARN-IDX-002 notices; see /doctor")),
        "{rows:?}"
    );
    assert!(
        !rows.iter().any(|row| row.contains("finding 0")),
        "the individual rows are folded away from the transcript: {rows:?}"
    );
    assert!(
        rows.iter().any(|row| row.contains("an ordinary notice")),
        "an uncoded notice is untouched: {rows:?}"
    );
    assert_eq!(
        timeline
            .iter()
            .filter(|item| matches!(&item.kind, burin_tui_state::TimelineKind::Notice(n) if n.code.is_some()))
            .count(),
        3,
        "folding is a render decision; every line stays in the timeline and stays searchable"
    );
}

/// The capability handshake reports a normal, intentional host subset: every
/// host serves some declared operations and not others. It is not actionable,
/// and it was the first thing a session put on screen, so it carries no
/// transcript row at all — folded or lone.
#[test]
fn the_capability_handshake_never_renders_in_the_transcript() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "start");
    for operation in ["editor.open", "editor.diff", "desktop.focus"] {
        timeline.push_coded_notice(
            format!(
                "[warn] HARN-CAP-008: connected host does not serve declared operation {operation}"
            ),
            "HARN-CAP-008",
        );
    }
    timeline.push_coded_notice("[warn] HARN-CAP-008: a lone one", "HARN-CAP-008");
    timeline.push_notice("an ordinary notice");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);

    assert!(
        !rows.iter().any(|row| row.contains("capability handshake")),
        "protocol bookkeeping must not reach primary UI: {rows:?}"
    );
    assert!(
        !rows.iter().any(|row| row.contains("HARN-CAP-008")),
        "{rows:?}"
    );
    assert!(
        !rows.iter().any(|row| row.contains("editor.open")),
        "{rows:?}"
    );
    assert!(
        rows.iter().any(|row| row.contains("an ordinary notice")),
        "an unrelated notice still renders: {rows:?}"
    );
    assert_eq!(
        timeline
            .iter()
            .filter(|item| matches!(&item.kind, burin_tui_state::TimelineKind::Notice(n) if n.code.is_some()))
            .count(),
        4,
        "suppression is a render decision; /doctor and the timeline keep every line"
    );
}

/// A single coded notice is not a group, and must render as itself rather than
/// as a summary of one.
#[test]
fn a_lone_coded_notice_renders_verbatim() {
    let mut timeline = TimelineStore::new();
    timeline.push_coded_notice("[warn] HARN-IDX-002: one finding", "HARN-IDX-002");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(
        rows.iter().any(|row| row.contains("one finding")),
        "{rows:?}"
    );
    assert!(
        !rows.iter().any(|row| row.contains("notices; see /doctor")),
        "one notice is not a group and must not read as a summary of one: {rows:?}"
    );
}

/// bc#8751's acceptance: someone scrolling back through a long session can
/// find where each of their own prompts starts without reading the text.
/// Every prompt opens one full-width bar, and the bar is the only row the
/// operator's lane label appears on, so the count of bars is the count of
/// turns.
#[test]
fn every_operator_prompt_opens_one_full_width_turn_separator() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "first prompt");
    timeline.append_message(MessageRole::Assistant, "an answer with **markdown**");
    timeline.append_message(MessageRole::User, "follow up");
    timeline.append_message(MessageRole::Assistant, "another answer");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);

    let bars: Vec<&String> = rows
        .iter()
        .filter(|r| **r == turn_separator_row())
        .collect();
    assert_eq!(bars.len(), 2, "one bar per prompt: {rows:?}");
    // The bar fills the panel exactly: a rule one cell too long wraps onto a
    // second row and reads as two separators for one turn.
    for bar in bars {
        assert_eq!(bar.chars().count(), TEST_WIDTH, "{bar:?}");
    }
    // The bare lane label is gone: the bar replaced it rather than joining it,
    // so a calmer transcript costs no extra row per turn.
    assert!(!rows.iter().any(|r| r == "You"), "{rows:?}");
}

/// A narrow terminal still gets a landmark rather than a wrapped rule.
#[test]
fn a_terminal_too_narrow_for_the_rule_still_names_the_lane() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "hi");
    let cache = TranscriptCache::new();
    let (text, _, _) = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), 4);
    let rows = joined(&text);
    assert_eq!(
        rows.first().map(String::as_str),
        Some("\u{2500}\u{2500} You")
    );
}

/// The ASCII glyph set (`--no-emoji`) draws the same bar out of hyphens.
#[test]
fn ascii_glyph_mode_draws_the_bar_without_box_drawing() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "hi");
    let cache = TranscriptCache::new();
    let config = RenderConfig::with_glyphs(crate::glyphs::GlyphSet::ascii());
    let (text, _, _) = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &config, 20);
    let rows = joined(&text);
    assert_eq!(
        rows.first().map(String::as_str),
        Some("-- You -------------")
    );
}

#[test]
fn renders_user_then_assistant() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "fix the bug");
    timeline.append_message(MessageRole::Assistant, "Done — see **the patch**.");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(rows.iter().any(|r| *r == turn_separator_row()));
    assert!(rows.iter().any(|r| r == "fix the bug"));
    assert!(rows.iter().any(|r| r == "Burin"));
    // Markdown-rendered assistant body keeps the bold word's text content.
    assert!(rows.iter().any(|r| r == "Done — see the patch."));
}

#[test]
fn mono_transcript_projects_cached_markdown_and_syntax_colors() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(
        MessageRole::Assistant,
        "# Result\n\n```rust\nfn main() {}\n```",
    );
    let cache = TranscriptCache::new();
    let config = RenderConfig::resolve_with_color_profile(
        false,
        "dark",
        burin_tui_state::AgentMode::default(),
        false,
        crate::termcaps::ColorProfile::Mono,
    );

    let (text, _, _) = transcript_text(
        &timeline,
        DEFAULT_VISIBLE_TURNS,
        &cache,
        &config,
        TEST_WIDTH,
    );
    assert_eq!(cache.parse_count(), 1);
    for span in text.lines.iter().flat_map(|line| line.spans.iter()) {
        assert!(matches!(span.style.fg, None | Some(Color::Reset)));
        assert!(matches!(span.style.bg, None | Some(Color::Reset)));
        assert!(matches!(
            span.style.underline_color,
            None | Some(Color::Reset)
        ));
    }
}

/// burin#4814. A terminal agent-loop failure is pushed as an ERROR-level
/// notice, and it must NOT read as an assistant "Burin" reply or as one more
/// quiet info notice: it renders behind a distinct `✗` marker in the
/// palette's `danger` color, bold on the first line. An ordinary info notice
/// stays quiet (`·` marker, muted `subtle` color) — this asserts the two are
/// visibly different, and that neither is the assistant lane.
#[test]
fn error_notice_renders_distinctly_not_as_assistant_or_info() {
    let config = cfg();
    let mut timeline = TimelineStore::new();
    timeline.push_notice("Model selected: openai/gpt-5.6-luna.");
    timeline
        .push_error_notice("Burin stopped before replying: openai HTTP 400 (openai/gpt-5.6-luna)");
    let cache = TranscriptCache::new();
    let (text, _, _) = transcript_text(
        &timeline,
        DEFAULT_VISIBLE_TURNS,
        &cache,
        &config,
        TEST_WIDTH,
    );

    // Not the assistant lane — a failure is never a "Burin" bubble.
    let rows = joined(&text);
    assert!(!rows.iter().any(|r| r == "Burin"));

    let first_span = |expected: &str| -> Span<'static> {
        text.lines
            .iter()
            .find(|line| line_text(line) == expected)
            .and_then(|line| line.spans.first().cloned())
            .unwrap_or_else(|| panic!("no exact line {expected:?}"))
    };

    // The error line: danger color + bold, behind the `✗` marker.
    let error_marker =
        first_span("✗ Burin stopped before replying: openai HTTP 400 (openai/gpt-5.6-luna)");
    assert_eq!(error_marker.content.as_ref(), "\u{2717} ");
    assert_eq!(error_marker.style.fg, Some(config.palette.danger));
    assert!(error_marker.style.add_modifier.contains(Modifier::BOLD));

    // The info line stays quiet: `·` marker, muted subtle color, no danger.
    let info_marker = first_span("- Model selected: openai/gpt-5.6-luna.");
    assert_eq!(info_marker.content.as_ref(), "- ");
    assert_ne!(info_marker.style.fg, Some(config.palette.danger));
    assert!(!info_marker.style.add_modifier.contains(Modifier::BOLD));
}

fn assistant_message(text: &str, turn_duration_ms: Option<u64>) -> Message {
    Message {
        id: "msg-1".to_string(),
        role: MessageRole::Assistant,
        text: text.to_string(),
        streaming: false,
        draft_state: burin_tui_state::DraftState::Settled,
        turn_duration_ms,
    }
}

#[test]
fn format_worked_for_humanizes_units() {
    assert_eq!(format_worked_for(0), "0s");
    assert_eq!(format_worked_for(900), "0s");
    assert_eq!(format_worked_for(36_000), "36s");
    assert_eq!(format_worked_for(90_000), "1m 30s");
    assert_eq!(format_worked_for(120_000), "2m");
    assert_eq!(format_worked_for(3_600_000), "1h");
    assert_eq!(format_worked_for(3_720_000), "1h 2m");
}

#[test]
fn assistant_header_shows_worked_for_suffix_when_enabled() {
    let message = assistant_message("done", Some(36_000));
    let config = cfg().with_density(TranscriptDensity::Standard);
    let header = line_text(&assistant_header_line(&message, &config));
    assert_eq!(header, "Burin worked for 36s");
}

/// A draft the completion judge sent back says so on its own header.
///
/// The presentation half of bc#8747. The state half lives with the event
/// sequence in the app crate; this proves a person actually sees it, because a
/// flag nothing renders fixes nothing.
#[test]
fn assistant_header_marks_a_draft_the_judge_sent_back() {
    let mut message = assistant_message("Implemented it. Final verification passed.", None);
    message.draft_state = burin_tui_state::DraftState::Superseded;
    let config = cfg().with_density(TranscriptDensity::Standard);
    assert_eq!(
        line_text(&assistant_header_line(&message, &config)),
        "Burin draft \u{2014} Burin kept working"
    );
}

/// A reply the verifier rejected at the end of the turn says it is unverified,
/// not that Burin kept working: the turn is over.
#[test]
fn assistant_header_marks_a_reply_the_check_rejected() {
    let mut message = assistant_message("Implemented it. Final verification passed.", None);
    message.draft_state = burin_tui_state::DraftState::Unverified;
    let config = cfg().with_density(TranscriptDensity::Standard);
    assert_eq!(
        line_text(&assistant_header_line(&message, &config)),
        "Burin not verified \u{2014} the check did not pass"
    );
}

/// The under-review state renders its own words, distinct from the vetoed
/// one. Two states that rendered the same would make the three-state type a
/// boolean wearing a costume.
#[test]
fn assistant_header_marks_a_reply_the_check_is_still_reading() {
    let mut message = assistant_message("Implemented it.", None);
    message.draft_state = burin_tui_state::DraftState::UnderReview;
    let config = cfg().with_density(TranscriptDensity::Standard);
    assert_eq!(
        line_text(&assistant_header_line(&message, &config)),
        "Burin checking this reply"
    );
}

/// The negative control, and the reason the marking is not folded into the
/// duration suffix: an ordinary reply keeps its bare header, so the case above
/// is measuring the mark rather than the header rendering at all.
#[test]
fn assistant_header_leaves_an_ordinary_reply_unmarked() {
    let message = assistant_message("Implemented it.", None);
    let config = cfg().with_density(TranscriptDensity::Standard);
    assert_eq!(
        line_text(&assistant_header_line(&message, &config)),
        "Burin"
    );
}

#[test]
fn assistant_header_omits_suffix_when_disabled_or_absent() {
    // Toggle off: bare header even with a duration recorded.
    let with_duration = assistant_message("done", Some(36_000));
    let off = cfg().with_density(TranscriptDensity::Minimal);
    assert_eq!(
        line_text(&assistant_header_line(&with_duration, &off)),
        "Burin"
    );
    // Toggle on but no duration (e.g. a non-final segment): bare header.
    let no_duration = assistant_message("done", None);
    let on = cfg().with_density(TranscriptDensity::Standard);
    assert_eq!(
        line_text(&assistant_header_line(&no_duration, &on)),
        "Burin"
    );
}

#[test]
fn runtime_feedback_is_recorded_without_primary_transcript_rows() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(
            MessageRole::User,
            "<runtime_feedback kind=\"pace_check\">Pace check: restate the plan and continue.</runtime_feedback>",
        );
    timeline.push_advisory(burin_tui_state::RuntimeAdvisory {
        kind: "required_tools".into(),
        body: "Internal tool guidance".into(),
    });
    let cache = TranscriptCache::new();
    let config = cfg();
    let (text, _, _) = transcript_text(
        &timeline,
        DEFAULT_VISIBLE_TURNS,
        &cache,
        &config,
        TEST_WIDTH,
    );
    let rows = joined(&text);
    assert!(rows.is_empty(), "{rows:?}");
    assert_eq!(timeline.iter().count(), 2, "recorded guidance is retained");
}

#[test]
fn mixed_runtime_feedback_user_message_renders_without_raw_xml() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(
            MessageRole::User,
            "visible user text\n<runtime_feedback kind=\"post_turn\">First runtime note.</runtime_feedback>\n<runtime_feedback kind=\"required_tool_nudge\">Second runtime note.</runtime_feedback>\nvisible tail",
        );
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert_eq!(
        rows,
        vec![
            // The operator really did speak in this one, so the turn opens.
            turn_separator_row().as_str(),
            "visible user text",
            "visible tail",
            "",
        ]
    );
}

#[test]
fn streaming_assistant_shows_caret() {
    let mut timeline = TimelineStore::new();
    timeline.begin_streaming();
    timeline.push_delta("partial answer");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(rows.iter().any(|r| r == "\u{2588}"), "rows: {rows:?}");
}

#[test]
fn empty_finalized_assistant_message_emits_no_lone_header() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "fix the bug");
    // A finalized assistant turn with no rendered body (e.g. a tool-only
    // turn whose narration was empty) must not strand a lone "Burin" header.
    timeline.append_message(MessageRole::Assistant, "");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(
        !rows.iter().any(|r| r == "Burin"),
        "no stranded assistant header for an empty finalized turn: {rows:?}"
    );
    // The user turn is still rendered normally.
    assert!(
        rows.iter().any(|r| *r == turn_separator_row()),
        "user turn separator present: {rows:?}"
    );
}

#[test]
fn windows_to_recent_turns_and_reports_elided() {
    let mut timeline = TimelineStore::new();
    for n in 0..10 {
        timeline.append_message(MessageRole::User, format!("turn {n}"));
    }
    let cache = TranscriptCache::new();
    // Window of 3 -> 7 elided, only turns 7,8,9 visible.
    let (text, elided, _) = transcript_text(&timeline, 3, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(elided, 7);
    let rows = joined(&text);
    assert!(rows.iter().any(|r| r == "\u{2026} 7 earlier turns"));
    assert!(rows.iter().any(|r| r == "turn 9"));
    assert!(rows.iter().any(|r| r == "turn 7"));
    assert!(!rows.iter().any(|r| r == "turn 6"));
}

#[test]
fn snapshot_conversation_with_pinned_peek_diff() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "Update the greeting.");
    timeline.begin_tool_call("t1", "edit");
    timeline.set_tool_input_preview("t1", "src/lib.rs, exact_patch");
    timeline.set_tool_detail_preview(
            "t1",
            "--- a/src/lib.rs\n+++ b/src/lib.rs\n@@ -1,3 +1,3 @@\n pub fn greet() {\n-    println!(\"hello\");\n+    println!(\"hi\");\n }",
        );
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("Edited src/lib.rs".into()));
    let t1 = timeline.tool_call("t1").unwrap().row_key;
    assert!(timeline.set_tool_peeked(t1, true));

    let cache = TranscriptCache::new();
    let mut terminal = terminal(58, 22);
    terminal
        .draw(|f| {
            render_transcript(
                f,
                f.area(),
                &timeline,
                0,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                None,
                0,
            );
        })
        .unwrap();
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn assistant_tool_notice_assistant_keeps_timeline_order() {
    let mut timeline = TimelineStore::new();
    timeline.set_streaming_text("checking");
    timeline.begin_tool_call("t1", "read");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("src/lib.rs".into()));
    timeline.push_notice("Model selected: local.");
    timeline.push_delta("done");
    timeline.finish_streaming();

    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    let assistant_before = rows.iter().position(|r| r == "checking").unwrap();
    let tool = rows
        .iter()
        .position(|r| r == "✓ Read src/lib.rs, 0.0s")
        .unwrap();
    // The notice row is the message itself (no "notice" kind-label), set
    // apart by a subtle dim leading marker rather than a shouty word.
    let notice = rows
        .iter()
        .position(|r| r == "- Model selected: local.")
        .unwrap();
    let assistant_after = rows.iter().position(|r| r == "done").unwrap();
    assert!(assistant_before < tool);
    assert!(tool < notice);
    assert!(notice < assistant_after);
    // No bare "notice" label line anywhere in the transcript.
    assert!(
        !rows.iter().any(|r| r.trim() == "notice"),
        "notice kind-label should be gone: {rows:?}"
    );
}

#[test]
fn visible_turns_from_env_falls_back() {
    // Unset env -> default. (We avoid mutating process env in tests to keep
    // them parallel-safe; this asserts the fallback path on absence.)
    std::env::remove_var("BURIN_TUI_VISIBLE_TURNS");
    assert_eq!(visible_turns_from_env(), DEFAULT_VISIBLE_TURNS);
}

#[test]
fn snapshot_conversation() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "Add a hello function.");
    timeline.append_message(
        MessageRole::Assistant,
        "Here's the function:\n\n```rust\nfn hello() {\n    println!(\"hi\");\n}\n```\n\nDone.",
    );
    timeline.begin_tool_call("t1", "edit");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("src/lib.rs".into()));

    let cache = TranscriptCache::new();
    let mut terminal = terminal(48, 20);
    terminal
        .draw(|f| {
            render_transcript(
                f,
                f.area(),
                &timeline,
                0,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                None,
                0,
            );
        })
        .unwrap();
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn snapshot_conversation_with_edit_diff_card() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "Update the greeting.");
    timeline.append_message(MessageRole::Assistant, "Applied the edit.");
    timeline.begin_tool_call("t1", "edit");
    timeline.set_tool_input_preview("t1", "src/lib.rs, exact_patch");
    timeline.set_tool_detail_preview(
            "t1",
            "--- a/src/lib.rs\n+++ b/src/lib.rs\n@@ -1,3 +1,3 @@\n pub fn greet() {\n-    println!(\"hello\");\n+    println!(\"hi\");\n }",
        );
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("Edited src/lib.rs".into()));

    let cache = TranscriptCache::new();
    let mut terminal = terminal(58, 22);
    terminal
        .draw(|f| {
            render_transcript(
                f,
                f.area(),
                &timeline,
                0,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                None,
                0,
            );
        })
        .unwrap();
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn snapshot_interleaved_timeline() {
    let mut timeline = TimelineStore::new();
    timeline.set_streaming_text("checking");
    timeline.begin_tool_call("t1", "read");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("src/lib.rs".into()));
    timeline.push_notice("Model selected: local.");
    timeline.push_delta("done");
    timeline.finish_streaming();

    let cache = TranscriptCache::new();
    let mut terminal = terminal(48, 16);
    terminal
        .draw(|f| {
            render_transcript(
                f,
                f.area(),
                &timeline,
                0,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                None,
                0,
            );
        })
        .unwrap();
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn oversized_scroll_clamps_to_rendered_bottom() {
    let mut timeline = TimelineStore::new();
    for n in 0..10 {
        timeline.append_message(MessageRole::User, format!("turn {n}"));
    }

    let cache = TranscriptCache::new();
    let mut terminal = terminal(32, 6);
    terminal
        .draw(|f| {
            render_transcript(
                f,
                f.area(),
                &timeline,
                u16::MAX,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                None,
                0,
            );
        })
        .unwrap();

    let rendered = terminal.backend().to_string();
    // The turn bar fills the 28-cell interior exactly: one cell more and it
    // would wrap, and the clamp would land on a rule row instead of the turn.
    assert_eq!(
        rendered,
        concat!(
            "\"╭──────────────────────────────╮\"\n",
            "\"│                              │\"\n",
            "\"│ ── You ───────────────────── │\"\n",
            "\"│ turn 9                       │\"\n",
            "\"│                              │\"\n",
            "\"╰──────────────────────────────╯\"\n",
        )
    );
}

#[test]
fn finalized_message_parses_markdown_once_then_hits_cache() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::Assistant, "Done — see **the patch**.");
    let cache = TranscriptCache::new();

    // First render parses the one assistant bubble exactly once.
    let (first, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(cache.parse_count(), 1);

    // Re-rendering the unchanged transcript reuses the cached parse — the
    // parse counter does not move, and the output is byte-identical.
    let (second, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(cache.parse_count(), 1, "second render must hit the cache");
    assert_eq!(joined(&first), joined(&second));
}

#[test]
fn streaming_growth_reparses_only_the_live_bubble() {
    let mut timeline = TimelineStore::new();
    // A finalized bubble that should parse once and never again.
    timeline.append_message(MessageRole::Assistant, "first **answer**");
    // A live streaming bubble that grows chunk by chunk.
    timeline.begin_streaming();
    let cache = TranscriptCache::new();

    // Frame 1: both the finalized bubble and the empty streaming bubble parse.
    let _ = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(cache.parse_count(), 2);

    // Each cumulative chunk grows the streaming bubble; only it re-parses,
    // while the finalized bubble stays a cache hit.
    timeline.set_streaming_text("partial");
    let _ = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(
        cache.parse_count(),
        3,
        "only the streaming bubble re-parses"
    );

    timeline.set_streaming_text("partial answer");
    let _ = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(
        cache.parse_count(),
        4,
        "only the streaming bubble re-parses"
    );

    // A frame with no content change re-parses nothing.
    let _ = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(cache.parse_count(), 4, "no content change -> no re-parse");
}

#[test]
fn content_change_invalidates_cache_and_reparses() {
    let cache = TranscriptCache::new();

    // A bubble with id `msg-1` and a short body parses once and caches.
    let mut timeline = TimelineStore::new();
    let id = timeline.append_message(MessageRole::Assistant, "short");
    assert_eq!(id, "msg-1");
    let (short, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(cache.parse_count(), 1);

    // The same id with the *same* body stays a cache hit.
    let _ = transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(cache.parse_count(), 1, "same id + same body stays cached");

    // A new store whose first bubble is also `msg-1` but with a different
    // body length: the content-hash mismatch must invalidate the stale entry
    // and re-parse, and the rendered body must reflect the *new* content.
    let mut grown = TimelineStore::new();
    let grown_id = grown.append_message(MessageRole::Assistant, "short but now a much longer body");
    assert_eq!(grown_id, "msg-1", "id collides; only the content differs");
    let (long, _, _) = transcript_text(&grown, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(
        cache.parse_count(),
        2,
        "content change for the same id invalidates and re-parses"
    );
    assert_ne!(joined(&short), joined(&long), "re-rendered the new body");
    assert_eq!(
        joined(&long),
        vec!["Burin", "short but now a much longer body", ""]
    );
}

#[test]
fn equal_length_content_change_invalidates_cache_and_reparses() {
    // A content change that preserves byte LENGTH must still invalidate: a
    // length-only key would return the stale parse and render the old body
    // (the missed-final-repaint forensics' secondary suspect). The
    // content-hash key catches it.
    let cache = TranscriptCache::new();

    let mut first = TimelineStore::new();
    let id = first.append_message(MessageRole::Assistant, "the files are doc.go and x.go");
    assert_eq!(id, "msg-1");
    let (before, _, _) = transcript_text(&first, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(cache.parse_count(), 1);

    // Same id, SAME byte length, different content (character swap).
    let mut edited = TimelineStore::new();
    let edited_id = edited.append_message(MessageRole::Assistant, "the files are doc.go and y.go");
    assert_eq!(edited_id, "msg-1", "id collides; byte length is identical");
    assert_eq!(
        first.messages().next().unwrap().text.len(),
        edited.messages().next().unwrap().text.len(),
        "the two bodies are the same byte length",
    );

    let (after, _, _) = transcript_text(&edited, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    assert_eq!(
        cache.parse_count(),
        2,
        "equal-length content change must re-parse, not return a stale render"
    );
    assert_ne!(joined(&before), joined(&after), "re-rendered the new body");
    assert_eq!(
        joined(&after),
        vec!["Burin", "the files are doc.go and y.go", ""]
    );
}

/// bc#6313 falsifier. During a turn the transcript's own last row must be the
/// activity row, directly below the user's message — that is where the eye is.
/// Asserting *placement*, not a spinner frame: an animating spinner in the
/// status bar proves animation, not that progress is presented where the user
/// is looking.
#[test]
fn in_flight_activity_is_the_last_transcript_row_below_the_user_message() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "book me a test flight");
    let cache = TranscriptCache::new();
    let mut terminal = terminal(60, 12);

    terminal
        .draw(|f| {
            render_transcript(
                f,
                f.area(),
                &timeline,
                0,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                Some(TranscriptTail::Activity(TurnActivity {
                    elapsed: std::time::Duration::from_secs(45),
                    since_activity: None,
                    detail: Some("book_test_flight"),
                })),
                0,
            );
        })
        .unwrap();

    let rendered = terminal.backend().to_string();
    let rows: Vec<&str> = rendered.lines().collect();
    // Drop the panel border and blank padding so "last row" means the last row
    // of conversation content. Box-drawing glyphs are matched by block rather
    // than by listing them, so a change of border style cannot silently turn a
    // border row into "content" and make this assertion vacuous.
    let is_chrome =
        |ch: char| ch.is_whitespace() || ch == '"' || ('\u{2500}'..='\u{257F}').contains(&ch);
    let content: Vec<(usize, String)> = rows
        .iter()
        .enumerate()
        .map(|(index, row)| (index, row.trim_matches(is_chrome).to_string()))
        .filter(|(_, row)| !row.is_empty())
        .collect();

    let (activity_index, activity_row) = content
        .last()
        .expect("the transcript rendered some content")
        .clone();
    assert!(
        activity_row.contains("Working") && activity_row.contains("book_test_flight"),
        "last transcript row must be the activity row, got {activity_row:?} in:\n{rendered}"
    );

    let user_index = content
        .iter()
        .find(|(_, row)| row.contains("book me a test flight"))
        .map(|(index, _)| *index)
        .expect("the user message rendered");
    assert!(
        activity_index > user_index,
        "activity row (line {activity_index}) must sit below the user message \
         (line {user_index}) in:\n{rendered}"
    );
}

/// The row is in-flight state, not chrome: an idle transcript must not carry it.
#[test]
fn idle_transcript_has_no_activity_row() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "book me a test flight");
    let cache = TranscriptCache::new();
    let mut terminal = terminal(60, 12);

    terminal
        .draw(|f| {
            render_transcript(
                f,
                f.area(),
                &timeline,
                0,
                DEFAULT_VISIBLE_TURNS,
                &cache,
                &cfg(),
                None,
                0,
            );
        })
        .unwrap();

    let rendered = terminal.backend().to_string();
    assert!(
        !rendered.contains("Working"),
        "an idle transcript must not paint an activity row, got:\n{rendered}"
    );
}

/// A purpose label renders as a section heading over the tool rows that
/// follow it — visibly a heading (info color, bold, rule marker), not an
/// assistant reply and not one more quiet notice.
#[test]
fn purpose_label_renders_as_a_heading_over_the_following_tool_rows() {
    let config = cfg();
    let mut timeline = TimelineStore::new();
    timeline.push_purpose_label("Searching for GitHub issues", false);
    timeline.begin_tool_call("t1", "grep");
    timeline.finish_tool_call("t1", StateToolStatus::Ok, Some("3 matches".into()));
    let cache = TranscriptCache::new();
    let (text, _, _) = transcript_text(
        &timeline,
        DEFAULT_VISIBLE_TURNS,
        &cache,
        &config,
        TEST_WIDTH,
    );

    let rows = joined(&text);
    let heading_index = rows
        .iter()
        .position(|row| row.contains("Searching for GitHub issues"))
        .expect("heading row");
    let tool_index = rows
        .iter()
        .position(|row| row.contains("3 matches") || row.contains("grep"))
        .unwrap_or_else(|| panic!("no tool row among {rows:?}"));
    assert!(
        heading_index < tool_index,
        "the heading must precede the calls it covers: {rows:?}"
    );
    assert!(!rows.iter().any(|row| row == "Burin"));

    let heading = text.lines[heading_index].clone();
    let marker = heading.spans.first().expect("marker span");
    assert_eq!(marker.content.as_ref(), "\u{2503} ");
    assert_eq!(marker.style.fg, Some(config.palette.info));
    let body = &heading.spans[1];
    assert_eq!(body.content.as_ref(), "Searching for GitHub issues");
    assert!(body.style.add_modifier.contains(Modifier::BOLD));
}

/// An inferred label is marked, so a summarizer's guess is never read as the
/// agent's own stated intent.
#[test]
fn inferred_purpose_label_is_marked_as_summarized() {
    let mut timeline = TimelineStore::new();
    timeline.push_purpose_label("Clearing caches", true);
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    assert!(
        rows.iter().any(|row| row.contains("(summarized)")),
        "inferred labels must be marked: {rows:?}"
    );
}

/// Repeating the same purpose is one section, not two identical headings.
#[test]
fn consecutive_duplicate_purpose_labels_collapse() {
    let mut timeline = TimelineStore::new();
    timeline.push_purpose_label("Searching for GitHub issues", false);
    timeline.push_purpose_label("Searching for GitHub issues", false);
    timeline.push_purpose_label("", false);
    assert_eq!(timeline.len(), 1);
}

// ---- density ----------------------------------------------------------------

/// A turn with something of every kind in it: prose, a run of same-name reads,
/// a mutating call, a failure, a handshake notice, and a purpose heading. One
/// timeline, rendered three ways, is the clearest statement of what each level
/// does and the fastest way to see a regression in any of them.
fn mixed_turn() -> TimelineStore {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "fix the auth bug");
    timeline.append_message(MessageRole::Assistant, "Looking at the auth module.");
    for (index, path) in ["auth.rs", "session.rs", "token.rs"].iter().enumerate() {
        let id = format!("r{index}");
        timeline.begin_tool_call(&id, "read");
        timeline.set_tool_input_preview(&id, *path);
        timeline.finish_tool_call(&id, StateToolStatus::Ok, Some("ok".into()));
    }
    timeline.push_coded_notice(
        "[warn] HARN-CAP-008: connected host does not serve declared operation editor.open",
        "HARN-CAP-008",
    );
    timeline.begin_tool_call("e0", "edit");
    timeline.set_tool_input_preview("e0", "auth.rs");
    timeline.finish_tool_call("e0", StateToolStatus::Ok, Some("1 file changed".into()));
    timeline.begin_tool_call("f0", "read");
    timeline.finish_tool_call("f0", StateToolStatus::Error, Some("no such file".into()));
    timeline
}

fn render_at(density: TranscriptDensity) -> Vec<String> {
    let timeline = mixed_turn();
    let cache = TranscriptCache::new();
    let config = cfg().with_density(density);
    let (text, _, _) = transcript_text(
        &timeline,
        DEFAULT_VISIBLE_TURNS,
        &cache,
        &config,
        TEST_WIDTH,
    );
    joined(&text)
        .into_iter()
        .filter(|row| !row.trim().is_empty())
        .collect()
}

#[test]
fn minimal_density_groups_by_name_and_hides_the_handshake_row() {
    let rows = render_at(TranscriptDensity::Minimal);
    insta::assert_debug_snapshot!(rows);
}

#[test]
fn standard_density_matches_the_shipped_rendering() {
    let rows = render_at(TranscriptDensity::Standard);
    insta::assert_debug_snapshot!(rows);
}

#[test]
fn full_density_folds_nothing_and_restores_the_handshake_row() {
    let rows = render_at(TranscriptDensity::Full);
    insta::assert_debug_snapshot!(rows);
}

/// The three levels must actually differ. Three snapshots can all be wrong in
/// the same way if the density never reaches the renderer, and each of them
/// would still pass on its own.
#[test]
fn the_three_densities_render_differently() {
    let minimal = render_at(TranscriptDensity::Minimal);
    let standard = render_at(TranscriptDensity::Standard);
    let full = render_at(TranscriptDensity::Full);
    assert_ne!(minimal, standard, "minimal did not reach the renderer");
    assert_ne!(standard, full, "full did not reach the renderer");
    assert!(
        minimal.len() < full.len(),
        "minimal must be shorter than full: {} vs {}",
        minimal.len(),
        full.len()
    );
}

#[test]
fn the_handshake_row_is_hidden_below_full_and_present_at_full() {
    let hidden = |density| {
        !render_at(density)
            .iter()
            .any(|row| row.contains("HARN-CAP-008"))
    };
    assert!(hidden(TranscriptDensity::Minimal));
    assert!(hidden(TranscriptDensity::Standard));
    assert!(
        !hidden(TranscriptDensity::Full),
        "full is an audit view; the row must come back"
    );
}

#[test]
fn a_failed_call_renders_as_its_own_row_at_every_density() {
    for density in TranscriptDensity::ALL {
        let rows = render_at(density);
        assert!(
            rows.iter().any(|row| row.contains("no such file")),
            "{density:?} folded a failure away: {rows:?}"
        );
    }
}

/// The falsifier for the leftover caret: a streaming segment that a notice
/// has since followed kept its caret, so the screen showed two. Only the
/// segment at the bottom is where text is arriving.
#[test]
fn only_the_tail_segment_carries_the_streaming_caret() {
    let mut timeline = TimelineStore::new();
    timeline.set_streaming_text("checking");
    timeline.push_notice("Reviewed the work: not finished yet.");
    let cache = TranscriptCache::new();
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let carets = joined(&text)
        .iter()
        .filter(|row| row.as_str() == "\u{2588}")
        .count();
    assert_eq!(carets, 0, "a segment with a notice below it is not live");

    timeline.push_delta(" more");
    let (text, _, _) =
        transcript_text(&timeline, DEFAULT_VISIBLE_TURNS, &cache, &cfg(), TEST_WIDTH);
    let rows = joined(&text);
    let carets = rows.iter().filter(|row| row.as_str() == "\u{2588}").count();
    assert_eq!(carets, 1, "{rows:?}");
    assert_eq!(
        rows.iter()
            .rev()
            .find(|row| !row.is_empty())
            .map(String::as_str),
        Some("\u{2588}")
    );
}

// Tool-row rendering: one line per call, the expanded gutter, peeks and spools.
#[path = "tool_row_tests.rs"]
mod tool_row_tests;

/// A link scrolled above the viewport must not lend its URL to the same word
/// in plain text that is still on screen.
#[test]
fn a_scrolled_away_link_never_marks_visible_plain_text() {
    let mut timeline = TimelineStore::new();
    timeline.append_message(MessageRole::User, "where?");
    let filler = (0..30)
        .map(|i| format!("Filler line {i}."))
        .collect::<Vec<_>>()
        .join("\n\n");
    let reply = format!("See [docs](https://off.example) first.\n\n{filler}\n\nThe docs folder.");
    timeline.append_message(MessageRole::Assistant, &reply);
    let cache = TranscriptCache::new();
    let painted = |scroll: u16| {
        let mut terminal = terminal(40, 10);
        terminal
            .draw(|f| {
                render_transcript(
                    f,
                    f.area(),
                    &timeline,
                    scroll,
                    DEFAULT_VISIBLE_TURNS,
                    &cache,
                    &cfg(),
                    None,
                    0,
                )
            })
            .unwrap();
        let buffer = terminal.backend().buffer().clone();
        buffer
            .content()
            .iter()
            .any(|cell| cell.symbol().contains("off.example"))
    };
    assert!(
        painted(0),
        "control: the link paints while its line is on screen"
    );
    assert!(
        !painted(u16::MAX),
        "the scrolled-away link painted visible plain text"
    );
}
