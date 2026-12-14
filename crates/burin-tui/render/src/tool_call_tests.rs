use super::*;
use crate::test_support::config as emoji;
// The shared leaf `TestBackend` snapshot helper (#1421); aliased to keep the
// existing call sites unchanged.
use crate::glyphs::GlyphSet;
use burin_tui_util::test_backend::render_text as render_to_backend;

#[path = "tool_call/tests/detail_counts.rs"]
mod detail_counts;

/// The ASCII-fallback render context (default theme).
fn ascii() -> RenderConfig {
    RenderConfig::with_glyphs(GlyphSet::ascii())
}

fn span_text(line: &Line<'_>) -> String {
    line.spans.iter().map(|s| s.content.as_ref()).collect()
}

#[test]
fn canonical_tool_rows_render_reported_outcomes() {
    let views = [
        ToolCallView::new("read_file", ToolStatus::Ok),
        ToolCallView::new("edit", ToolStatus::Ok),
        ToolCallView::new("edit", ToolStatus::Error),
        ToolCallView::new("edit", ToolStatus::Interrupted),
    ];
    let lines: Vec<Line<'static>> = views
        .iter()
        .map(|view| compact_row(view, &ascii()))
        .collect();
    let terminal = render_to_backend(Text::from(lines), 80, 4);
    let rows: Vec<String> = (0..4)
        .map(|y| {
            (0..80)
                .map(|x| terminal.backend().buffer()[(x, y)].symbol())
                .collect::<String>()
                .trim_end()
                .to_string()
        })
        .collect();
    let expected = ["Read", "Edited", "Edit failed", "Edit stopped"];
    let failing: Vec<_> = rows
        .iter()
        .zip(expected)
        .filter(|(row, label)| !row.contains(*label))
        .map(|(_, label)| label)
        .collect();
    println!(
        "TOOL_PRESENTATION_RENDERER {}",
        serde_json::json!({
            "schema": "burin.tool-presentation.tui.v1", "expected":4, "observed":rows.len(),
            "pending":0, "failingNames":failing, "rows":rows,
        })
    );
    assert!(failing.is_empty(), "{rows:?}");
}

#[test]
fn status_glyph_emoji_and_ascii() {
    // Canonical glyphs from `status-glyphs.ts`: ok/fail/pending/in_progress.
    assert_eq!(
        status_glyph(ToolStatus::Ok, &emoji()).content.as_ref(),
        "\u{2713}" // ✓
    );
    assert_eq!(
        status_glyph(ToolStatus::Error, &emoji()).content.as_ref(),
        "\u{2715}" // ✕
    );
    assert_eq!(
        status_glyph(ToolStatus::Pending, &emoji()).content.as_ref(),
        "\u{25cc}" // ◌
    );
    assert_eq!(
        status_glyph(ToolStatus::Running, &emoji()).content.as_ref(),
        "\u{23f3}" // ⏳
    );

    assert_eq!(
        status_glyph(ToolStatus::Ok, &ascii()).content.as_ref(),
        "OK"
    );
    assert_eq!(
        status_glyph(ToolStatus::Error, &ascii()).content.as_ref(),
        "X"
    );
    assert_eq!(
        status_glyph(ToolStatus::Pending, &ascii()).content.as_ref(),
        "..."
    );
    assert_eq!(
        status_glyph(ToolStatus::Running, &ascii()).content.as_ref(),
        "..."
    );
}

#[test]
fn status_glyph_colors_match_palette() {
    let cfg = emoji();
    assert_eq!(
        status_glyph(ToolStatus::Ok, &cfg).style.fg,
        Some(cfg.palette.success)
    );
    assert_eq!(
        status_glyph(ToolStatus::Error, &cfg).style.fg,
        Some(cfg.palette.danger)
    );
    assert_eq!(
        status_glyph(ToolStatus::Running, &cfg).style.fg,
        Some(cfg.palette.warning)
    );
    assert_eq!(
        status_glyph(ToolStatus::Pending, &cfg).style.fg,
        Some(cfg.palette.subtle)
    );
}

#[test]
fn compact_row_has_bold_label_and_dim_summary() {
    let view = ToolCallView {
        name: "read".into(),
        status: ToolStatus::Ok,
        summary: Some("src/lib.rs".into()),
        input_preview: None,
        purpose: None,
        output_preview: None,
        output_line_count: None,
        detail_preview: None,
        output_spool: None,
        expanded: false,
        peeked: false,
        duration: None,
        authorization: None,
    };
    let line = compact_row(&view, &emoji());
    // glyph, space, PAST-tense label, " · ", summary (no duration captured).
    assert_eq!(span_text(&line), "\u{2713} Read src/lib.rs");
    let label_span = line
        .spans
        .iter()
        .find(|s| s.content.as_ref() == "Read")
        .expect("label span");
    assert!(label_span.style.add_modifier.contains(Modifier::BOLD));
}

#[test]
fn compact_row_error_label_is_danger() {
    let cfg = emoji();
    let view = ToolCallView::new("run", ToolStatus::Error);
    let line = compact_row(&view, &cfg);
    // `run` failed, so the label is the failed form, not `Ran`, and it is
    // in the danger lane (bc#9003).
    let label_span = line
        .spans
        .iter()
        .find(|s| s.content.as_ref() == "Command failed")
        .expect("label span");
    assert_eq!(label_span.style.fg, Some(cfg.palette.danger));
}

#[test]
fn failed_command_keeps_failure_details_beside_its_stated_purpose() {
    let mut view = ToolCallView::new("run", ToolStatus::Error);
    view.input_preview = Some("git status --short".into());
    view.purpose = Some("Check project status.".into());
    view.output_preview = Some("Exit 1, permission denied".into());
    let text = span_text(&collapsed_row(&view, &ascii(), 120));
    assert!(
        text.contains("git command: Check project status."),
        "{text}"
    );
    assert!(text.contains("Exit 1, permission denied"), "{text}");
    assert!(!text.contains("Ran "), "{text}");
}

#[test]
fn successful_command_keeps_useful_output_without_the_exit_zero() {
    let mut view = ToolCallView::new("run", ToolStatus::Ok);
    view.input_preview = Some("cargo test".into());
    view.purpose = Some("Run the tests.".into());
    view.output_preview = Some("Exit 0, 12 passed".into());
    let text = span_text(&collapsed_row(&view, &ascii(), 120));
    assert!(text.contains("12 passed"), "{text}");
    assert!(!text.contains("Exit 0"), "{text}");
}

/// bc#10649: a stopped edit's proposed diff is not what it did. The row
/// states the typed stop outcome where a finished edit shows `+N −M`.
#[test]
fn a_stopped_edit_row_states_its_outcome_instead_of_its_diff() {
    let view = ToolCallView {
        name: "edit".into(),
        status: ToolStatus::Interrupted,
        summary: None,
        input_preview: Some("test_calc.py, create".into()),
        purpose: None,
        output_preview: Some("stopped after its change was applied".into()),
        output_line_count: None,
        detail_preview: Some("@@ -0,0 +1,2 @@\n+one\n+two".into()),
        output_spool: None,
        expanded: false,
        peeked: false,
        duration: None,
        authorization: None,
    };
    let text = span_text(&collapsed_row(&view, &ascii(), 120));
    assert!(text.contains("Edit stopped"), "{text}");
    assert!(
        text.contains("stopped after its change was applied"),
        "{text}"
    );
    assert!(!text.contains("+2"), "{text}");
}

#[test]
fn compact_row_omits_empty_summary() {
    let view = ToolCallView {
        name: "edit".into(),
        status: ToolStatus::Running,
        summary: Some(String::new()),
        input_preview: None,
        purpose: None,
        output_preview: None,
        output_line_count: None,
        detail_preview: None,
        output_spool: None,
        expanded: false,
        peeked: false,
        duration: None,
        authorization: None,
    };
    let line = compact_row(&view, &ascii());
    // Running -> status.in_progress ascii is "..."; present-tense `Editing`.
    assert_eq!(span_text(&line), "... Editing");
}

#[test]
fn action_label_flips_present_to_past_across_lifecycle() {
    // Present tense while in flight…
    assert_eq!(action_label("read", ToolStatus::Pending), "Reading");
    assert_eq!(action_label("read", ToolStatus::Running), "Reading");
    // …past tense once it has done what it names…
    assert_eq!(action_label("read", ToolStatus::Ok), "Read");
    // …and a failed form when it has not, so the word never contradicts
    // the glyph beside it (bc#9003).
    assert_eq!(action_label("read", ToolStatus::Error), "Read failed");
    // A representative spread of the verb table.
    assert_eq!(action_label("run", ToolStatus::Running), "Running");
    assert_eq!(action_label("run", ToolStatus::Ok), "Ran");
    assert_eq!(action_label("edit", ToolStatus::Running), "Editing");
    assert_eq!(action_label("edit", ToolStatus::Ok), "Edited");
    assert_eq!(action_label("search", ToolStatus::Running), "Searching");
    assert_eq!(action_label("search", ToolStatus::Ok), "Searched");
    assert_eq!(action_label("write", ToolStatus::Ok), "Wrote");
    assert_eq!(action_label("list", ToolStatus::Ok), "Listed");
}

/// THE FALSIFIER FOR bc#9003, on the visual surface.
///
/// The dogfood row was `\u{2715} Edited` above a diff of a change the
/// approval policy refused, so the mark said it failed and the word said
/// it happened. A reader counting what changed counted this file.
///
/// The pre-fix word is asserted ABSENT by name: an assertion that only
/// looks for the new wording would pass on a row that printed both, and
/// "Edited" is what a reader would act on.
#[test]
fn a_refused_edit_does_not_say_it_edited_anything() {
    let view = ToolCallView {
        name: "apply_patch".into(),
        status: ToolStatus::Error,
        summary: Some("docs/build-slots.md, exact_patch".into()),
        ..Default::default()
    };
    let row = span_text(&compact_row(&view, &emoji()));

    assert!(row.contains("Edit failed"), "{row:?}");
    assert!(!row.contains("Edited"), "{row:?}");
}

/// The same shape for a search that did not run. A search row is the other
/// half of the class (bc#8998): whatever the row says, it must not be the
/// past tense of an activity that did not take place.
#[test]
fn a_search_that_failed_does_not_say_it_searched() {
    let view = ToolCallView {
        name: "search".into(),
        status: ToolStatus::Error,
        summary: Some("pattern: diff|pull request|review|PR".into()),
        ..Default::default()
    };
    let row = span_text(&compact_row(&view, &emoji()));

    assert!(row.contains("Search failed"), "{row:?}");
    assert!(!row.contains("Searched"), "{row:?}");
}

/// The positive control. A check that refuses every past tense would pass
/// the two tests above while making a successful edit unreadable.
#[test]
fn an_edit_that_happened_still_says_it_edited() {
    let view = ToolCallView {
        name: "apply_patch".into(),
        status: ToolStatus::Ok,
        summary: Some("docs/build-slots.md".into()),
        ..Default::default()
    };
    let row = span_text(&compact_row(&view, &emoji()));

    assert!(row.contains("Edited"), "{row:?}");
    assert!(!row.contains("failed"), "{row:?}");
}

/// A fold of refused edits is a fold of things that did not happen, and it
/// reads as a clause rather than a count glued to one: `Edit failed, 3
/// files`, never `Edited 3 files`.
#[test]
fn a_folded_run_of_refused_edits_does_not_say_it_edited_them() {
    let views = vec![
        ToolCallView::new("apply_patch", ToolStatus::Error),
        ToolCallView::new("apply_patch", ToolStatus::Error),
        ToolCallView::new("apply_patch", ToolStatus::Error),
    ];
    let row = span_text(&named_group_row(&views, &emoji()));

    assert!(row.contains("Edit failed, 3 files"), "{row:?}");
    assert!(!row.contains("Edited"), "{row:?}");
}

#[test]
fn action_label_is_case_insensitive_and_substring_tolerant() {
    // Namespaced / suffixed / cased names still resolve to the same verb.
    assert_eq!(action_label("fs.read", ToolStatus::Ok), "Read");
    assert_eq!(action_label("READ", ToolStatus::Ok), "Read");
    assert_eq!(action_label("read_file", ToolStatus::Running), "Reading");
    assert_eq!(action_label("apply_patch", ToolStatus::Ok), "Edited");
}

#[test]
fn action_label_humanizes_an_unknown_tool_rather_than_inventing_a_verb() {
    // No verb is invented for an unknown tool, but its identifier is not
    // handed to a person wearing its separators either (bc#8753).
    assert_eq!(
        action_label("frobnicate", ToolStatus::Running),
        "Frobnicate"
    );
    assert_eq!(action_label("frobnicate", ToolStatus::Ok), "Frobnicate");
    assert_eq!(
        action_label("book_test_flight", ToolStatus::Ok),
        "Book test flight"
    );
}

#[test]
fn format_action_duration_scales_subsecond_to_minutes() {
    assert_eq!(format_action_duration(Duration::from_millis(400)), "0.4s");
    assert_eq!(format_action_duration(Duration::ZERO), "0.0s");
    assert_eq!(format_action_duration(Duration::from_secs(12)), "12s");
    assert_eq!(format_action_duration(Duration::from_secs(59)), "59s");
    assert_eq!(format_action_duration(Duration::from_secs(60)), "1:00");
    assert_eq!(format_action_duration(Duration::from_secs(130)), "2:10");
}

/// The falsifier for the "one line per tool call" ask: a read that came
/// back as a numbered file body, wrapped in the model's framing, is still one
/// row naming the file, the lines read and the time, with nothing of the body.
#[test]
fn a_collapsed_read_is_one_line_with_its_extent_and_a_right_aligned_duration() {
    let view = ToolCallView {
            name: "look".into(),
            status: ToolStatus::Ok,
            input_preview: Some("src/main.rs".into()),
            purpose: None,
            output_preview: Some(
                "[result of look]\nContent hash: abc (pass it back)\n1\tfn main() {\n2\t}\n[end of look result]"
                    .into(),
            ),
            output_line_count: Some(2),
            duration: Some(Duration::from_millis(100)),
            ..Default::default()
        };
    let text = compact_block(&view, &emoji(), 60);
    assert_eq!(text.lines.len(), 1);
    let row = span_text(&text.lines[0]);
    assert!(row.contains(" src/main.rs, 2 lines"), "{row}");
    assert!(row.ends_with("0.1s"), "{row}");
    assert_eq!(UnicodeWidthStr::width(row.as_str()), 60, "{row}");
    assert!(!row.contains("Content hash"), "{row}");
}

#[test]
fn an_unknown_full_extent_is_not_inferred_from_the_retained_preview() {
    let view = ToolCallView {
        name: "look".into(),
        status: ToolStatus::Ok,
        input_preview: Some("billing.py".into()),
        output_preview: Some("1 first\n2 second\n3 third\n4 fourth".into()),
        ..Default::default()
    };
    let row = span_text(&compact_block(&view, &emoji(), 80).lines[0]);
    assert!(row.contains("billing.py"), "{row}");
    assert!(!row.contains("4 lines"), "{row}");
}

#[test]
fn a_semantic_search_summary_keeps_its_match_count() {
    let view = ToolCallView {
        name: "search".into(),
        status: ToolStatus::Ok,
        input_preview: Some("needle".into()),
        output_preview: Some("search \"needle\", 7 matches".into()),
        output_line_count: Some(8),
        ..Default::default()
    };
    let row = span_text(&compact_block(&view, &emoji(), 80).lines[0]);
    assert!(row.contains("7 matches"), "{row}");
    assert!(!row.contains("8 lines"), "{row}");
}

#[test]
fn a_collapsed_edit_counts_its_diff_instead_of_showing_it() {
    let view = ToolCallView {
        name: "edit".into(),
        status: ToolStatus::Ok,
        input_preview: Some("src/lib.rs, exact_patch".into()),
        purpose: None,
        output_preview: Some("Edited src/lib.rs".into()),
        detail_preview: Some(
            "--- a/src/lib.rs\n+++ b/src/lib.rs\n@@ -1 +1 @@\n-old\n+new\n+more".into(),
        ),
        ..Default::default()
    };
    let text = compact_block(&view, &emoji(), 80);
    assert_eq!(text.lines.len(), 1);
    assert!(span_text(&text.lines[0]).ends_with("+2 \u{2212}1"));
}

/// A replayed call often has no kept input. Its row must not promote the
/// model's `[result of …]` wrapper into the target slot, nor say the same
/// result twice.
#[test]
fn a_row_without_input_names_its_result_once_without_model_framing() {
    let text = "[result of verify]\nCommand running in background. Handle: h-1";
    let view = ToolCallView {
        name: "verify".into(),
        status: ToolStatus::Ok,
        summary: Some(text.into()),
        output_preview: Some(text.into()),
        ..Default::default()
    };
    let row = span_text(&compact_block(&view, &emoji(), 80).lines[0]);
    assert_eq!(
        row.trim_end(),
        "\u{2713} Verify Command running in background. Handle: h-1"
    );
}

#[test]
fn an_explored_row_that_does_not_fit_counts_the_rest() {
    let views: Vec<ToolCallView> = (0..6)
        .map(|n| ToolCallView {
            name: "look".into(),
            status: ToolStatus::Ok,
            input_preview: Some(format!("src/module_{n}.rs")),
            purpose: None,
            ..Default::default()
        })
        .collect();
    let row = span_text(&coalesced_read_row(&views, &emoji(), 60));
    assert!(UnicodeWidthStr::width(row.as_str()) <= 60, "{row}");
    assert!(row.ends_with(" more"), "{row}");
    let all = span_text(&coalesced_read_row(&views[..2], &emoji(), 60));
    assert!(!all.contains("more"), "{all}");
}

/// The expanded view keeps metadata and body apart: the body sits in a
/// gutter, numbered lines get their own dim column, and the model's framing
/// never reaches the screen.
#[test]
fn an_expanded_read_puts_its_body_in_a_numbered_gutter_without_model_framing() {
    let view = ToolCallView {
        name: "look".into(),
        status: ToolStatus::Ok,
        input_preview: Some("src/main.rs".into()),
        purpose: None,
        output_preview: Some(
            "[result of look]\nContent hash: abc\n1\tfn main() {\n2\t}\n[end of look result]"
                .into(),
        ),
        ..Default::default()
    };
    let joined: Vec<String> = verbose_block(&view, &emoji(), 60)
        .lines
        .iter()
        .map(span_text)
        .collect();
    assert_eq!(joined[1], "  \u{2502}    1  fn main() {");
    assert_eq!(joined[2], "  \u{2502}    2  }");
    assert_eq!(joined.len(), 3, "{joined:?}");
}

#[test]
fn verbose_block_has_header_and_sections() {
    let view = ToolCallView {
        name: "run".into(),
        status: ToolStatus::Ok,
        summary: Some("exit 0".into()),
        input_preview: Some("{ cmd: \"cargo test\" }".into()),
        purpose: None,
        output_preview: Some("running 3 tests\nok".into()),
        output_line_count: None,
        detail_preview: None,
        output_spool: None,
        expanded: false,
        peeked: false,
        duration: None,
        authorization: None,
    };
    let text = verbose_block(&view, &emoji(), 60);
    let joined: Vec<String> = text.lines.iter().map(span_text).collect();
    // The collapsed row, then the body in the gutter. The input is the
    // row's target, so it is not repeated as metadata.
    assert!(joined[0].starts_with("\u{2713} Ran { cmd: \"cargo test\" }"));
    assert_eq!(joined[1], "  \u{2502} running 3 tests");
    assert_eq!(joined[2], "  \u{2502} ok");
    assert_eq!(joined.len(), 3);
}

// --- Snapshot tests (insta) ---

#[test]
fn snapshot_compact_rows_emoji() {
    let rows = [
        ToolCallView {
            name: "read".into(),
            status: ToolStatus::Ok,
            summary: Some("src/lib.rs, lines 1-40".into()),
            ..Default::default()
        },
        ToolCallView {
            name: "run".into(),
            status: ToolStatus::Error,
            summary: Some("exit 1, cargo test".into()),
            ..Default::default()
        },
        ToolCallView {
            name: "search".into(),
            status: ToolStatus::Running,
            summary: Some("pattern: TODO".into()),
            ..Default::default()
        },
        ToolCallView {
            name: "edit".into(),
            status: ToolStatus::Pending,
            summary: Some("queued".into()),
            ..Default::default()
        },
    ];
    let cfg = emoji();
    let lines: Vec<Line<'static>> = rows.iter().map(|v| compact_row(v, &cfg)).collect();
    let terminal = render_to_backend(Text::from(lines), 50, 6);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn snapshot_compact_rows_ascii() {
    let rows = [
        ToolCallView {
            name: "read".into(),
            status: ToolStatus::Ok,
            summary: Some("src/lib.rs".into()),
            ..Default::default()
        },
        ToolCallView {
            name: "run".into(),
            status: ToolStatus::Error,
            summary: Some("exit 1".into()),
            ..Default::default()
        },
        ToolCallView {
            name: "search".into(),
            status: ToolStatus::Running,
            summary: Some("pattern: TODO".into()),
            ..Default::default()
        },
        ToolCallView {
            name: "edit".into(),
            status: ToolStatus::Pending,
            summary: Some("queued".into()),
            ..Default::default()
        },
    ];
    let cfg = ascii();
    let lines: Vec<Line<'static>> = rows.iter().map(|v| compact_row(v, &cfg)).collect();
    let terminal = render_to_backend(Text::from(lines), 50, 6);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn snapshot_verbose_block() {
    let view = ToolCallView {
        output_line_count: None,
        name: "run".into(),
        status: ToolStatus::Ok,
        summary: Some("exit 0".into()),
        input_preview: Some("{ cmd: \"cargo test --all\" }".into()),
        purpose: None,
        output_preview: Some(
            "running 3 tests\ntest a ... ok\ntest b ... ok\ntest c ... ok\ntest result: ok".into(),
        ),
        detail_preview: None,
        output_spool: None,
        expanded: false,
        peeked: false,
        duration: None,
        authorization: None,
    };
    let terminal = render_to_backend(verbose_block(&view, &emoji(), 50), 50, 8);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn snapshot_verbose_block_with_diff_preview() {
    let view = ToolCallView {
            output_line_count: None,
            name: "edit".into(),
            status: ToolStatus::Ok,
            summary: Some("src/lib.rs, +1 -1".into()),
            input_preview: Some("src/lib.rs, exact_patch".into()),
            purpose: None,
            output_preview: Some("Edited src/lib.rs".into()),
            detail_preview: Some(
                "--- a/src/lib.rs\n+++ b/src/lib.rs\n@@ -1,3 +1,3 @@\n fn keep() {}\n-    old_call();\n+    new_call();"
                    .into(),
            ),
            output_spool: None,
            expanded: false,
            peeked: false,
            duration: None,
            authorization: None,
        };
    let terminal = render_to_backend(verbose_block(&view, &emoji(), 62), 62, 12);
    insta::assert_snapshot!(terminal.backend());
}

#[test]
fn verbose_block_shows_spooled_result() {
    let view = ToolCallView {
        output_line_count: None,
        name: "run".into(),
        status: ToolStatus::Ok,
        summary: Some("large output spooled".into()),
        input_preview: Some("cargo test".into()),
        purpose: None,
        output_preview: Some("first line\nsecond line".into()),
        detail_preview: None,
        output_spool: Some(ToolResultSpoolView {
            path: ".burin/tool-results/t1.txt".into(),
            byte_len: 4096,
            line_count: 32,
        }),
        expanded: false,
        peeked: false,
        duration: None,
        authorization: None,
    };
    let text = verbose_block(&view, &emoji(), 60);
    let joined: Vec<String> = text.lines.iter().map(span_text).collect();
    assert!(joined
        .iter()
        .any(|line| line == "  full output: .burin/tool-results/t1.txt (32 lines, 4.0 KiB)"));
}

#[test]
fn snapshot_result_preview_truncated() {
    let output = (1..=10)
        .map(|n| format!("output line {n}"))
        .collect::<Vec<_>>()
        .join("\n");
    let terminal = render_to_backend(result_preview(&output, 4, &emoji()), 50, 6);
    insta::assert_snapshot!(terminal.backend());
}
