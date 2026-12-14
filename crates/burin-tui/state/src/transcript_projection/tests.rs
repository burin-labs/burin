//! Grouping-rule tests, negative controls first.
//!
//! The rule is only worth anything if the *breaks* work. A grouper that folds
//! everything passes every positive test, so each break has its own named test
//! and each one asserts two groups rather than merely "not one".

use std::time::SystemTime;

use super::*;
use crate::messages::MessageRole;
use crate::timeline::NoticeLevel;

fn item(seq: u64, kind: TimelineKind) -> TimelineItem {
    TimelineItem {
        seq,
        ts: SystemTime::UNIX_EPOCH,
        kind,
    }
}

fn tool(seq: u64, name: &str) -> TimelineItem {
    let mut entry = ToolCallEntry::new(seq, format!("tc_{seq}"), name, ToolStatus::Ok);
    entry.input_preview = Some(format!("{name} target"));
    item(seq, TimelineKind::ToolCall(Box::new(entry)))
}

fn tool_with(seq: u64, name: &str, tweak: impl FnOnce(&mut ToolCallEntry)) -> TimelineItem {
    let mut base = tool(seq, name);
    if let TimelineKind::ToolCall(entry) = &mut base.kind {
        tweak(entry);
    }
    base
}

fn prose(seq: u64, role: MessageRole) -> TimelineItem {
    item(
        seq,
        TimelineKind::Message(Message::new(format!("msg-{seq}"), role, "some prose")),
    )
}

fn notice(seq: u64, text: &str, level: NoticeLevel, code: Option<&str>) -> TimelineItem {
    item(
        seq,
        TimelineKind::Notice(Notice {
            text: text.to_string(),
            level,
            code: code.map(ToString::to_string),
        }),
    )
}

fn label(seq: u64, text: &str) -> TimelineItem {
    item(
        seq,
        TimelineKind::PurposeLabel(PurposeLabel {
            text: text.to_string(),
            inferred: false,
        }),
    )
}

/// `Read ×7`-shaped summary of the projection, for assertions that care about
/// arrangement rather than payloads.
fn shape(blocks: &[TranscriptBlock<'_>]) -> Vec<String> {
    blocks
        .iter()
        .map(|block| match block {
            TranscriptBlock::Message(message) => format!("message:{:?}", message.role),
            TranscriptBlock::PurposeLabel(label) => format!("label:{}", label.text),
            TranscriptBlock::Notice(notice) => format!("notice:{}", notice.text),
            TranscriptBlock::NoticeGroup { code, count } => format!("notices:{code}x{count}"),
            TranscriptBlock::ToolCall(entry) => format!("tool:{}", entry.name),
            TranscriptBlock::ToolGroup { entries, .. } => {
                format!("tools:{}x{}", entries[0].name, entries.len())
            }
        })
        .collect()
}

// ---- the positive case ------------------------------------------------------

#[test]
fn minimal_groups_consecutive_same_name_calls_by_count() {
    let items: Vec<TimelineItem> = (1..=7).map(|seq| tool(seq, "read")).collect();
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(shape(&blocks), vec!["tools:readx7"]);
}

#[test]
fn recorded_model_guidance_has_no_row_and_does_not_break_tool_groups() {
    let items = [
        tool(1, "read"),
        item(
            2,
            TimelineKind::Advisory(crate::RuntimeAdvisory {
                kind: "required_tools".into(),
                body: "Internal guidance".into(),
            }),
        ),
        tool(3, "read"),
    ];
    for density in [TranscriptDensity::Minimal, TranscriptDensity::Standard] {
        assert_eq!(shape(&project(items.iter(), density)), vec!["tools:readx2"]);
    }
    assert_eq!(
        shape(&project(items.iter(), TranscriptDensity::Full)),
        vec!["tool:read", "tool:read"]
    );
    assert!(matches!(items[1].kind, TimelineKind::Advisory(_)));
}

#[test]
fn minimal_starts_a_new_group_when_the_tool_name_changes() {
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        tool(3, "edit"),
        tool(4, "edit"),
        tool(5, "edit"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(shape(&blocks), vec!["tools:readx2", "tools:editx3"]);
}

// ---- negative controls: each break, proven separately -----------------------

#[test]
fn interleaved_assistant_prose_breaks_a_group() {
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        prose(3, MessageRole::Assistant),
        tool(4, "read"),
        tool(5, "read"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(
        shape(&blocks),
        vec!["tools:readx2", "message:Assistant", "tools:readx2"],
        "prose between two runs must yield two groups, not one of four"
    );
}

#[test]
fn an_interleaved_user_message_breaks_a_group() {
    // A mid-turn steer reaches the transcript as a user message. It is the
    // single most important thing that must not be folded into a tool run.
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        prose(3, MessageRole::User),
        tool(4, "read"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(
        shape(&blocks),
        vec!["tools:readx2", "message:User", "tool:read"]
    );
}

#[test]
fn an_approval_decision_breaks_a_group_at_every_density() {
    // A group that spans an approval tells the reader the calls ran without
    // interruption. The decision is why the rows after it exist, so it is
    // promoted to actionable and survives even the quietest density.
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        notice(
            3,
            "Approved: run tests",
            NoticeLevel::Info,
            Some(crate::notice_class::BURIN_APPROVAL_CODE),
        ),
        tool(4, "read"),
        tool(5, "read"),
    ];
    for density in [TranscriptDensity::Minimal, TranscriptDensity::Standard] {
        let blocks = project(items.iter(), density);
        assert!(
            shape(&blocks).contains(&"notice:Approved: run tests".to_string()),
            "{density:?} folded an approval away: {:?}",
            shape(&blocks)
        );
    }
    assert_eq!(
        shape(&project(items.iter(), TranscriptDensity::Minimal)),
        vec!["tools:readx2", "notice:Approved: run tests", "tools:readx2"]
    );
}

#[test]
fn an_error_notice_breaks_a_group() {
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        notice(3, "The turn stopped.", NoticeLevel::Error, None),
        tool(4, "read"),
        tool(5, "read"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(
        shape(&blocks),
        vec!["tools:readx2", "notice:The turn stopped.", "tools:readx2"]
    );
}

#[test]
fn a_purpose_label_breaks_a_group_and_heads_the_next_one() {
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        label(3, "Checking the auth module"),
        tool(4, "read"),
        tool(5, "read"),
        tool(6, "read"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(
        shape(&blocks),
        vec![
            "tools:readx2",
            "label:Checking the auth module",
            "tools:readx3"
        ]
    );
}

#[test]
fn a_failed_call_is_never_inside_a_group() {
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        tool_with(3, "read", |entry| entry.status = ToolStatus::Error),
        tool(4, "read"),
        tool(5, "read"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(
        shape(&blocks),
        vec!["tools:readx2", "tool:read", "tools:readx2"],
        "a failure must keep its own row rather than be summed into a count"
    );
}

/// A routine command that ended in failure (non-zero exit, timeout, kill, or
/// block reaches the timeline as `Error`) keeps its own row inside a fold of
/// successful routine work.
#[test]
fn a_failed_routine_command_never_folds_into_the_activity_row() {
    for name in ["run", "verify", "poll_command", "wait_command"] {
        let items = [
            tool(1, "run"),
            tool(2, "run"),
            tool_with(3, name, |entry| entry.status = ToolStatus::Error),
            tool(4, "run"),
            tool(5, "run"),
        ];
        let blocks = project(items.iter(), TranscriptDensity::Standard);
        assert_eq!(
            shape(&blocks),
            vec![
                "tools:runx2".to_string(),
                format!("tool:{name}"),
                "tools:runx2".to_string()
            ],
            "a failed {name} must stay visible"
        );
    }
}

#[test]
fn a_pinned_row_stays_addressable_and_splits_the_run() {
    for pin in [
        (|entry: &mut ToolCallEntry| entry.expanded = true) as fn(&mut ToolCallEntry),
        |entry: &mut ToolCallEntry| entry.peeked = true,
    ] {
        let items = [
            tool(1, "read"),
            tool(2, "read"),
            tool_with(3, "read", pin),
            tool(4, "read"),
            tool(5, "read"),
        ];
        let blocks = project(items.iter(), TranscriptDensity::Minimal);
        assert_eq!(
            shape(&blocks),
            vec!["tools:readx2", "tool:read", "tools:readx2"]
        );
    }
}

#[test]
fn an_evicted_preview_keeps_its_own_row() {
    let items = [
        tool(1, "read"),
        tool_with(2, "read", |entry| entry.output_preview_evicted = true),
        tool(3, "read"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(shape(&blocks), vec!["tool:read", "tool:read", "tool:read"]);
}

/// A diff no longer forces the detail block, so at Minimal an edit that
/// carries one folds with its neighbours like any other edit. A pinned row
/// (`/peek`) still keeps its own row.
#[test]
fn a_diff_carrying_call_folds_like_any_other_at_minimal() {
    let items = [
        tool(1, "edit"),
        tool_with(2, "edit", |entry| {
            entry.detail_preview = Some("@@ -1 +1 @@".to_string());
        }),
        tool(3, "edit"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(shape(&blocks), vec!["tools:editx3"]);

    let items = [
        tool(1, "edit"),
        tool_with(2, "edit", |entry| entry.peeked = true),
        tool(3, "edit"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(shape(&blocks), vec!["tool:edit", "tool:edit", "tool:edit"]);
}

// ---- density-dependent keys -------------------------------------------------

#[test]
fn standard_folds_exploration_across_differing_names() {
    let items = [tool(1, "read"), tool(2, "search"), tool(3, "glob")];
    let blocks = project(items.iter(), TranscriptDensity::Standard);
    assert!(
        matches!(
            blocks.as_slice(),
            [TranscriptBlock::ToolGroup {
                key: ToolGroupKey::Exploration,
                entries
            }] if entries.len() == 3
        ),
        "standard keeps the shipped exploration fold: {:?}",
        shape(&blocks)
    );
}

#[test]
fn standard_never_folds_mutating_calls() {
    let items = [tool(1, "edit"), tool(2, "edit"), tool(3, "edit")];
    let blocks = project(items.iter(), TranscriptDensity::Standard);
    assert_eq!(
        shape(&blocks),
        vec!["tool:edit", "tool:edit", "tool:edit"],
        "grouping real work is a minimal-density choice, not the default"
    );
}

#[test]
fn minimal_folds_mutating_calls_that_standard_leaves_alone() {
    let items = [tool(1, "edit"), tool(2, "edit"), tool(3, "edit")];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(shape(&blocks), vec!["tools:editx3"]);
}

#[test]
fn minimal_does_not_fold_two_different_exploration_names_together() {
    // The one place minimal is *louder* than standard: it groups by identity,
    // so `read` and `search` are different facts and stay apart.
    let items = [tool(1, "read"), tool(2, "search")];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(shape(&blocks), vec!["tool:read", "tool:search"]);
}

#[test]
fn full_folds_nothing_at_all() {
    let items: Vec<TimelineItem> = (1..=5).map(|seq| tool(seq, "read")).collect();
    let blocks = project(items.iter(), TranscriptDensity::Full);
    assert_eq!(shape(&blocks).len(), 5, "full is the audit view");
    assert!(blocks
        .iter()
        .all(|block| matches!(block, TranscriptBlock::ToolCall(_))));
}

// ---- notices ----------------------------------------------------------------

#[test]
fn a_hidden_notice_does_not_break_a_run_it_sits_inside() {
    // The handshake census is invisible at standard. If it still broke the run,
    // the reader would see two exploration rows with nothing between them and
    // no way to find out why.
    let items = [
        tool(1, "read"),
        tool(2, "search"),
        notice(3, "handshake row", NoticeLevel::Info, Some("HARN-CAP-008")),
        tool(4, "glob"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Standard);
    assert!(
        matches!(
            blocks.as_slice(),
            [TranscriptBlock::ToolGroup { entries, .. }] if entries.len() == 3
        ),
        "a row nobody can see must not rearrange the rows they can: {:?}",
        shape(&blocks)
    );
}

#[test]
fn the_same_notice_breaks_the_run_once_full_makes_it_visible() {
    let items = [
        tool(1, "read"),
        tool(2, "search"),
        notice(3, "handshake row", NoticeLevel::Info, Some("HARN-CAP-008")),
        tool(4, "glob"),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Full);
    assert_eq!(
        shape(&blocks),
        vec![
            "tool:read",
            "tool:search",
            "notice:handshake row",
            "tool:glob"
        ]
    );
}

#[test]
fn consecutive_same_code_notices_fold_and_an_error_never_joins_them() {
    let items = [
        notice(1, "gap one", NoticeLevel::Info, Some("HARN-XYZ-001")),
        notice(2, "gap two", NoticeLevel::Info, Some("HARN-XYZ-001")),
        notice(3, "gap three", NoticeLevel::Error, Some("HARN-XYZ-001")),
        notice(4, "gap four", NoticeLevel::Info, Some("HARN-XYZ-001")),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Standard);
    assert_eq!(
        shape(&blocks),
        vec![
            "notices:HARN-XYZ-001x2",
            "notice:gap three",
            "notice:gap four"
        ]
    );
}

#[test]
fn minimal_keeps_actionable_notices_and_drops_informational_ones() {
    let items = [
        notice(1, "Copied 3 code blocks.", NoticeLevel::Info, None),
        notice(
            2,
            "The turn stopped: no provider key.",
            NoticeLevel::Error,
            None,
        ),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Minimal);
    assert_eq!(
        shape(&blocks),
        vec!["notice:The turn stopped: no provider key."]
    );
}

#[test]
fn an_empty_timeline_projects_to_nothing() {
    let items: Vec<TimelineItem> = Vec::new();
    for density in TranscriptDensity::ALL {
        assert!(project(items.iter(), density).is_empty());
    }
}

#[test]
fn every_visible_tool_call_survives_projection_at_every_density() {
    // A grouper that loses rows passes an arrangement test. Count the members.
    let items = [
        tool(1, "read"),
        tool(2, "read"),
        prose(3, MessageRole::Assistant),
        tool_with(4, "read", |entry| entry.status = ToolStatus::Error),
        tool(5, "edit"),
        tool(6, "edit"),
    ];
    let expected = 5;
    for density in TranscriptDensity::ALL {
        let blocks = project(items.iter(), density);
        let seen: usize = blocks
            .iter()
            .map(|block| match block {
                TranscriptBlock::ToolCall(_) => 1,
                TranscriptBlock::ToolGroup { entries, .. } => entries.len(),
                _ => 0,
            })
            .sum();
        assert_eq!(seen, expected, "{density:?} lost or duplicated a tool call");
    }
}

/// One waiting state: while a watcher (`wait_command`) is in flight the
/// activity row already names the wait, so the watcher has no row. Once it
/// finishes it is routine work and folds into the command's activity row.
#[test]
fn an_in_flight_command_watcher_has_no_row_of_its_own() {
    let items = [
        tool(1, "run"),
        tool_with(2, "wait_command", |entry| {
            entry.status = ToolStatus::Running
        }),
    ];
    let blocks = project(items.iter(), TranscriptDensity::Standard);
    assert_eq!(shape(&blocks), vec!["tool:run"]);

    let items = [tool(1, "run"), tool(2, "wait_command")];
    let blocks = project(items.iter(), TranscriptDensity::Standard);
    assert_eq!(shape(&blocks), vec!["tools:runx2"]);
}
