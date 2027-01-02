//! Linear, screen-reader-first transcript layout.
//!
//! When screen-reader mode is active
//! ([`RenderConfig::accessible`](crate::RenderConfig::accessible)), the app
//! draws this flat, top-to-bottom stream instead of the 2D panel layout.
//!
//! Why a separate layout instead of conditionals inside the panel renderer:
//!   - Screen readers need *document order*. Flex columns, overlays, and a
//!     bottom status bar scramble the order assistive tech announces text in.
//!   - Every block is prefixed with a landmark tag (`[user]`, `[assistant]`,
//!     `[advisory]`, `[tool]`, `[event]`, `[error]`, `[notice]`). SR users skim
//!     those tags the way sighted users skim color.
//!   - Spinners are flat text via [`RenderConfig::spinner_label`] — a static
//!     `Working…`, never the braille frame ticker.
//!
//! This takes immutable borrows of the stores plus the [`RenderConfig`] and
//! draws a single wrapped [`Paragraph`]. Only the render cache's measured
//! bottom offset changes; there is no I/O or Harn dependency.

use std::time::Instant;

use ratatui::layout::Rect;
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::{Paragraph, Wrap};
use ratatui::Frame;

use burin_tui_widgets::dim_style_with;

use burin_tui_state::{
    project, AgentStatus, Message, MessageRole, RuntimeStore, TimelineStore, ToolCallEntry,
    ToolGroupKey, ToolStatus, TranscriptBlock,
};

use crate::config::RenderConfig;
use crate::transcript::TranscriptCache;
use crate::wrap::max_scroll_for_text;

/// Landmark prefix every block opens with — the "ARIA" of a TTY. SR navigation
/// skims for `[assistant]` / `[tool]` the way a browser SR user skims for
/// headings.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Landmark {
    Event,
    User,
    Assistant,
    Advisory,
    Tool,
    Error,
    Notice,
}

impl Landmark {
    /// The bracketed tag text, e.g. `[assistant]`.
    fn tag(self) -> &'static str {
        match self {
            Landmark::Event => "[event]",
            Landmark::User => "[user]",
            Landmark::Assistant => "[assistant]",
            Landmark::Advisory => "[advisory]",
            Landmark::Tool => "[tool]",
            Landmark::Error => "[error]",
            Landmark::Notice => "[notice]",
        }
    }

    /// A muted style for the leading tag so the prose reads as primary while the
    /// landmark stays visually (and audibly, via the bracket convention)
    /// secondary. Errors keep the tag red so the urgency carries.
    fn tag_style(self, config: &RenderConfig) -> Style {
        match self {
            Landmark::Error => Style::default()
                .fg(config.palette.danger)
                .add_modifier(Modifier::BOLD),
            _ => dim_style_with(config.palette.subtle),
        }
    }
}

/// Push one landmarked line: `[tag] <body>`. Multi-line bodies repeat the tag
/// on each line so every row stays independently navigable (a screen reader
/// lands on `[assistant]` no matter which wrapped row it stops on). Empty bodies
/// still emit the tag so the structure is announced.
fn push_landmarked(
    lines: &mut Vec<Line<'static>>,
    landmark: Landmark,
    body: &str,
    config: &RenderConfig,
) {
    let mut pushed = false;
    for raw in body.split('\n') {
        lines.push(Line::from(vec![
            Span::styled(landmark.tag(), landmark.tag_style(config)),
            Span::raw(" "),
            Span::raw(raw.to_string()),
        ]));
        pushed = true;
    }
    if !pushed {
        lines.push(Line::from(Span::styled(
            landmark.tag(),
            landmark.tag_style(config),
        )));
    }
}

/// The lifecycle word a spoken row adds while a call is still in flight.
///
/// Terminal calls take their wording from the shared vocabulary instead, which
/// is the only thing allowed to say whether the call did what it names.
fn in_flight_state_label(status: ToolStatus) -> &'static str {
    match status {
        ToolStatus::Pending => burin_tui_util::localization::translate("queued"),
        _ => burin_tui_util::localization::translate("started"),
    }
}

/// Lay out a single tool call as a landmarked line. Failed/aborted calls use the
/// `[error]` landmark; everything else uses `[tool]`.
fn push_tool_call(lines: &mut Vec<Line<'static>>, call: &ToolCallEntry, config: &RenderConfig) {
    // The spoken row takes its words from the same vocabulary the visual row
    // does, in the form the outcome allows (bc#9003). Before this it read the
    // wire identifier and a state word — `apply_patch — failed` — so the one
    // reader who cannot see the row was handed a protocol token, and the two
    // renderers named one runtime fact two ways.
    let action = burin_tui_state::action_label(&call.name, call.status.action_outcome());
    let headline = if !call.status.is_terminal() && call.approval_wait_started_at.is_some() {
        burin_tui_util::localization::translate("Awaiting approval").to_string()
    } else if call.status.is_terminal() {
        action
    } else {
        format!("{action} — {}", in_flight_state_label(call.status))
    };
    let summary = if call.name == "run" {
        let view = crate::tool_projection::tool_view(call);
        let (target, extent) = crate::tool_call::row_parts(&view);
        let parts = [target, extent].into_iter().flatten().collect::<Vec<_>>();
        (!parts.is_empty()).then(|| parts.join(", "))
    } else {
        call.output_preview
            .clone()
            .or_else(|| call.input_preview.clone())
    };
    let body = match summary {
        Some(s) if !s.trim().is_empty() => format!("{headline}: {}", s.trim()),
        _ => headline,
    };
    // The authorisation is spoken too. A screen-reader user cannot see the
    // dimmed aside the visual row carries, and dropping it here would leave
    // exactly the reader who most needs it unable to tell an approved run
    // from one that ran unasked (bc#8751).
    let body = match call.authorization.and_then(|authorization| {
        burin_tui_state::authorization_marker(authorization, config.density)
    }) {
        Some(marker) => format!("{body}. {marker}"),
        None => body,
    };
    let landmark = match call.status {
        ToolStatus::Error | ToolStatus::ParseAborted => Landmark::Error,
        _ => Landmark::Tool,
    };
    push_landmarked(lines, landmark, &body, config);
}

/// Announce a folded run of tool calls.
///
/// The count and the way to undo the fold are both spoken, because a screen
/// reader user cannot see that a group is collapsed or that a key would expand
/// it. Sighted readers get the same facts from the row and the footer.
fn push_tool_group(
    lines: &mut Vec<Line<'static>>,
    key: ToolGroupKey<'_>,
    entries: &[&ToolCallEntry],
    config: &RenderConfig,
) {
    let failed = entries
        .iter()
        .any(|entry| matches!(entry.status, ToolStatus::Error | ToolStatus::ParseAborted));
    let landmark = if failed {
        Landmark::Error
    } else {
        Landmark::Tool
    };
    // The label comes from the group key, exactly as it does on the visual
    // surface. Reading the first entry's name instead would announce
    // "read 3 files" for a run of read, search, and glob, which is the very
    // divergence between the two renderers this projection exists to remove.
    //
    // Both the label and the subject route through the shared tool vocabulary
    // (bc#8753): a screen reader must never be handed `wait_command`, and it
    // cannot convey a `\u{d7}3` multiplier at all.
    //
    // A failed fold is spoken as a failure too: the label and its count clause
    // come from the same owner the visual fold reads, so neither surface can
    // announce `Edited 3 files` for three edits that did not happen (bc#9003).
    let phrase = match key {
        ToolGroupKey::Exploration => burin_tui_state::GroupPhrase {
            label: crate::tool_call::activity_fold_label(
                entries.iter().map(|entry| entry.name.as_str()),
                false,
            )
            .to_string(),
            count_clause: burin_tui_util::localized_format!(" {} calls", entries.len()),
        },
        _ => entries
            .first()
            .map(|entry| {
                // One failure makes the fold a failure, the same coalescing the
                // visual fold does. Reading only the first entry's status would
                // announce three edits as done because the first one was.
                let outcome = if failed {
                    burin_tui_state::ActionOutcome::Failed
                } else {
                    entry.status.action_outcome()
                };
                burin_tui_state::group_phrase(&entry.name, outcome, entries.len(), |text| {
                    burin_tui_util::localization::translate(text).to_owned()
                })
            })
            .unwrap_or_else(|| burin_tui_state::GroupPhrase {
                label: burin_tui_util::localization::translate("Tool").to_string(),
                count_clause: burin_tui_util::localized_format!(" {} calls", entries.len()),
            }),
    };
    // The same authorisation aside the visual group carries, from the same
    // owner. A screen reader losing it at the folding densities is the one
    // place the fix for bc#8751 would have been silently undone.
    let authorization = burin_tui_state::group_authorization_marker(
        entries.iter().map(|entry| entry.authorization),
        config.density,
    )
    .map(|marker| format!(", {marker}"))
    .unwrap_or_default();
    let body = burin_tui_util::localized_format!(
        "{}{} grouped{authorization}. Press ctrl+t for full detail.",
        phrase.label,
        phrase.count_clause,
        authorization = authorization
    );
    push_landmarked(lines, landmark, &body, config);
}

fn push_notice(lines: &mut Vec<Line<'static>>, notice: &str, config: &RenderConfig) {
    push_landmarked(lines, Landmark::Notice, notice, config);
}

/// Lay out one transcript message. User → `[user]`, assistant → `[assistant]`,
/// system → `[event]`. The assistant body is shown as plain prose because
/// screen-reader mode is optimized for flat text.
fn push_message(lines: &mut Vec<Line<'static>>, message: &Message, config: &RenderConfig) {
    match message.role {
        MessageRole::User => {
            let text = crate::advisory::user_message_text(&message.text);
            if !text.trim().is_empty() {
                push_landmarked(lines, Landmark::User, &text, config);
            }
        }
        MessageRole::Assistant => {
            let body = if message.text.is_empty() && message.streaming {
                "(streaming…)"
            } else if message.text.is_empty() {
                "(no content)"
            } else {
                &message.text
            };
            // A reply the completion check is holding or has sent back must
            // not be announced like the turn's answer, so the spoken landmark
            // opens with the same state the visual header shows (bc#8747).
            match crate::transcript::draft_state_label(message.draft_state) {
                Some(label) => push_landmarked(
                    lines,
                    Landmark::Assistant,
                    &format!("({label}) {body}"),
                    config,
                ),
                None => push_landmarked(lines, Landmark::Assistant, body, config),
            }
        }
        MessageRole::System => push_landmarked(lines, Landmark::Event, &message.text, config),
    }
}

/// Flatten a HUD span builder's output into a single screen-reader line, trimming
/// the visual lead-in glyphs (`·`, `⏱`, the pulse glyph) and surrounding padding
/// the sighted-mode chips carry. Returns `None` when the builder emitted nothing
/// (e.g. the pace cut rule is not armed), so the caller can skip the line.
fn hud_line(spans: &[Span<'static>]) -> Option<String> {
    let joined: String = spans.iter().map(|s| s.content.as_ref()).collect();
    let cleaned = joined
        .trim()
        .trim_start_matches(['⏱', '⚙'])
        .trim()
        .to_string();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}

/// Build the full linear transcript [`Text`] from the stores + config. Split out
/// from [`render_linear`] so it is unit-testable without a `Frame`/backend.
///
/// `now` anchors the liveness signals (quiet-age heartbeat) emitted while a run
/// is in flight, mirroring the sighted-mode header chips.
pub fn linear_text(
    timeline: &TimelineStore,
    runtime: &RuntimeStore,
    config: &RenderConfig,
    spinner_frame: usize,
    now: Instant,
) -> Text<'static> {
    let mut lines: Vec<Line<'static>> = Vec::new();

    push_landmarked(
        &mut lines,
        Landmark::Event,
        "Burin TUI — screen reader mode.",
        config,
    );
    push_landmarked(
        &mut lines,
        Landmark::Event,
        "Use /accessibility off to return to the full layout, or /help for commands.",
        config,
    );

    // The same projection the sighted transcript uses. Grouping decided here
    // would be grouping decided twice, and the accessible surface is exactly
    // the one nobody notices drifting.
    for block in project(timeline.iter(), config.density) {
        match block {
            TranscriptBlock::Message(message) => push_message(&mut lines, message, config),
            TranscriptBlock::ToolCall(call) => push_tool_call(&mut lines, call, config),
            TranscriptBlock::ToolGroup { key, entries } => {
                push_tool_group(&mut lines, key, &entries, config)
            }
            TranscriptBlock::Notice(notice) => push_notice(&mut lines, &notice.text, config),
            TranscriptBlock::NoticeGroup { code, count } => push_notice(
                &mut lines,
                &burin_tui_util::localized_format!(
                    "{count} {code} notices, folded. Run /doctor for the detail.",
                    code = code,
                    count = count
                ),
                config,
            ),
            // Screen-reader mode has no visual grouping to lean on, so the
            // heading says what it is heading rather than relying on position.
            TranscriptBlock::PurposeLabel(label) => {
                let spoken = if label.inferred {
                    burin_tui_util::localized_format!("Purpose (summarized): {}", label.text)
                } else {
                    burin_tui_util::localized_format!("Purpose: {}", label.text)
                };
                push_landmarked(&mut lines, Landmark::Event, &spoken, config);
            }
        }
    }

    // A flat, static "Working…" spinner while a turn is in flight — never the
    // braille ticker (config forces ASCII/static in accessible mode).
    if runtime.status() == AgentStatus::Running {
        let running = runtime.running_header(now);
        let activity = crate::activity::TurnActivity {
            elapsed: running
                .as_ref()
                .map(|header| header.elapsed)
                .unwrap_or_default(),
            since_activity: running.as_ref().and_then(|header| header.since_activity),
            detail: running.as_ref().and_then(|header| header.phase.as_deref()),
        };
        let label = crate::activity::activity_label(&activity, config, spinner_frame);
        push_landmarked(&mut lines, Landmark::Event, &label, config);

        if let Some(spend) = hud_line(&crate::spend::spend_hud_spans(
            runtime.spent(),
            runtime.input_tokens(),
            runtime.output_tokens(),
            runtime.spend_limits(),
            config,
        )) {
            push_landmarked(&mut lines, Landmark::Event, &spend, config);
        }
    }

    push_landmarked(&mut lines, Landmark::Event, "Prompt:", config);

    Text::from(lines)
}

/// Draw the linear screen-reader transcript into `area`. No bordered panel and
/// no overlays — a single wrapped, scrollable [`Paragraph`] in document order.
///
/// `scroll` is a vertical line offset or the tail-follow sentinel. The cache
/// records the wrapped bottom offset so paging can leave tail-following.
#[allow(clippy::too_many_arguments)]
pub fn render_linear(
    frame: &mut Frame,
    area: Rect,
    timeline: &TimelineStore,
    runtime: &RuntimeStore,
    config: &RenderConfig,
    scroll: u16,
    cache: &TranscriptCache,
    spinner_frame: usize,
    now: Instant,
    unanswered: bool,
) {
    let mut text = linear_text(timeline, runtime, config, spinner_frame, now);
    if unanswered {
        // Spoken before the closing "Prompt:" line, like everything above it.
        let mut label = Vec::new();
        push_notice(&mut label, crate::transcript::unanswered_label(), config);
        let before_prompt = text.lines.len().saturating_sub(1);
        text.lines.splice(before_prompt..before_prompt, label);
    }
    let max_scroll = max_scroll_for_text(&text, area.width, area.height);
    cache.record_viewport_max_scroll(max_scroll);
    let scroll = scroll.min(max_scroll);
    let paragraph = Paragraph::new(text)
        .wrap(Wrap { trim: false })
        .scroll((scroll, 0));
    frame.render_widget(paragraph, area);
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_state::AgentMode;
    use burin_tui_util::test_backend::terminal;

    fn line_text(line: &Line<'_>) -> String {
        line.spans.iter().map(|s| s.content.as_ref()).collect()
    }

    fn joined(text: &Text<'_>) -> Vec<String> {
        text.lines.iter().map(line_text).collect()
    }

    fn now() -> Instant {
        Instant::now()
    }

    #[test]
    fn renders_landmarked_document_order() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "Add a hello function.");
        timeline.append_message(MessageRole::Assistant, "Done. Added hello().");
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let text = linear_text(&timeline, &runtime, &cfg, 0, now());
        let rows = joined(&text);

        // Header landmarks first.
        assert!(rows[0].starts_with("[event] Burin TUI — screen reader mode."));
        // User and assistant blocks in document order with landmark tags.
        assert!(rows.iter().any(|r| r == "[user] Add a hello function."));
        assert!(rows.iter().any(|r| r == "[assistant] Done. Added hello()."));
        // Trailing prompt landmark.
        assert!(rows.last().unwrap() == "[event] Prompt:");
    }

    /// A screen-reader user must hear that a reply was not verified, the same
    /// way the visual header shows it, not just the reply text (bc#8747).
    #[test]
    fn unverified_reply_is_announced_as_not_verified() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::Assistant, "Done. Added hello().");
        assert!(timeline.set_last_assistant_draft_state(burin_tui_state::DraftState::Unverified));
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let rows = joined(&linear_text(&timeline, &runtime, &cfg, 0, now()));
        assert!(
            rows.iter().any(|r| {
                r
                == "[assistant] (not verified \u{2014} the check did not pass) Done. Added hello()."
            }),
            "{rows:?}"
        );
    }

    #[test]
    fn runtime_feedback_is_recorded_without_primary_transcript_rows() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(
            MessageRole::User,
            "<runtime_feedback kind=\"required_tools\">Call the required tools before finishing.</runtime_feedback>",
        );
        timeline.push_advisory(burin_tui_state::RuntimeAdvisory {
            kind: "required_tools".into(),
            body: "Internal tool guidance".into(),
        });
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let text = linear_text(&timeline, &runtime, &cfg, 0, now());
        let rows = joined(&text);
        assert!(
            rows.iter().all(|row| !row.contains("runtime_feedback")
                && !row.contains("required tools")
                && !row.contains("Internal tool guidance")
                && !row.starts_with("[advisory]")),
            "{rows:?}"
        );
        assert!(
            !rows.iter().any(|r| r.starts_with("[user]")),
            "harness advisory must not be attributed to the user, got {rows:?}"
        );
        assert_eq!(timeline.iter().count(), 2, "recorded guidance is retained");
        timeline.append_message(MessageRole::User, "Keep this prompt\n<runtime_feedback kind=\"post_turn\">Internal note</runtime_feedback>\nand this tail");
        let rows = joined(&linear_text(&timeline, &runtime, &cfg, 0, now()));
        assert!(
            rows.iter().any(|row| row == "[user] Keep this prompt"),
            "{rows:?}"
        );
        assert!(
            rows.iter().any(|row| row.contains("and this tail")),
            "{rows:?}"
        );
        assert!(
            rows.iter().all(|row| !row.contains("Internal note")),
            "{rows:?}"
        );
    }

    #[test]
    fn running_turn_renders_static_working_spinner() {
        let timeline = TimelineStore::new();
        let mut runtime = RuntimeStore::new();
        runtime.set_status(AgentStatus::Running);
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        // Even with a non-zero frame, the SR spinner is the static "Working…".
        let text = linear_text(&timeline, &runtime, &cfg, 5, now());
        let rows = joined(&text);
        assert!(
            rows.iter().any(|r| r == "[event] Working\u{2026}"),
            "expected static Working… spinner, got {rows:?}"
        );
        // No braille frame leaked in.
        assert!(rows.iter().all(|r| !r.contains('\u{280b}')));
    }

    #[test]
    fn running_turn_surfaces_liveness_events_once_each() {
        use burin_tui_state::SpendLimits;

        let timeline = TimelineStore::new();
        let mut runtime = RuntimeStore::new();
        runtime.set_status(AgentStatus::Running);
        // Cumulative spend so the spend line carries real figures.
        runtime.record_llm_call(1000, 200, 0.12);
        runtime.set_spend_limits(SpendLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
        });
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let text = linear_text(&timeline, &runtime, &cfg, 0, now());
        let rows = joined(&text);

        // Accessible liveness line. The visual heartbeat chip is hidden for
        // recent activity to avoid duplicating the header's running state.
        let heartbeat_lines = rows
            .iter()
            .filter(|r| r.as_str() == "[event] Working\u{2026}")
            .count();
        assert_eq!(heartbeat_lines, 1, "exactly one heartbeat event: {rows:?}");
        // Cumulative spend line ($ figure).
        let spend_lines = rows
            .iter()
            .filter(|r| r.starts_with("[event]") && r.contains('$'))
            .count();
        assert_eq!(spend_lines, 1, "exactly one spend event: {rows:?}");
    }

    #[test]
    fn idle_turn_emits_no_liveness_events() {
        let timeline = TimelineStore::new();
        let mut runtime = RuntimeStore::new();
        runtime.record_llm_call(1000, 200, 0.12);
        // Status is Idle (default) — no run in flight, so no liveness chips.
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let text = linear_text(&timeline, &runtime, &cfg, 0, now());
        let rows = joined(&text);
        assert!(
            rows.iter()
                .all(|r| !r.contains('$') && !r.contains("pace:")),
            "no liveness events off-turn: {rows:?}"
        );
    }

    #[test]
    fn failed_tool_call_uses_error_landmark() {
        let mut timeline = TimelineStore::new();
        timeline.begin_tool_call("t1", "run");
        timeline.update_tool_status("t1", ToolStatus::Error);
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let text = linear_text(&timeline, &runtime, &cfg, 0, now());
        let rows = joined(&text);
        assert!(
            rows.iter().any(|r| r.starts_with("[error] Command failed")),
            "expected error landmark for failed tool, got {rows:?}"
        );
    }

    #[test]
    fn accessible_command_row_announces_the_stated_purpose() {
        let mut timeline = TimelineStore::new();
        timeline.begin_tool_call("t1", "run");
        timeline.set_tool_input_preview("t1", "git status --short");
        timeline.set_tool_purpose("t1", "Check the project status");
        timeline.update_tool_status("t1", ToolStatus::Ok);
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let rows = joined(&linear_text(&timeline, &runtime, &cfg, 0, now()));
        assert!(
            rows.iter()
                .any(|row| row.contains("git command: Check the project status")),
            "{rows:?}"
        );
        assert!(
            !rows.iter().any(|row| row.contains("git status --short")),
            "{rows:?}"
        );
    }

    /// THE FALSIFIER FOR bc#9003, on the screen-reader surface.
    ///
    /// This renderer is the one that keeps a fixed defect: the visual row and
    /// the spoken row are two renderers over one fact, and a fix applied to
    /// only the first leaves the reader who cannot see the glyph with nothing
    /// but the word. Before this, the spoken row read `apply_patch — failed`,
    /// which is a wire identifier and a state name rather than product words.
    #[test]
    fn a_refused_edit_is_spoken_as_a_failure_not_as_an_edit() {
        let mut timeline = TimelineStore::new();
        timeline.begin_tool_call("t1", "apply_patch");
        timeline.finish_tool_call(
            "t1",
            ToolStatus::Error,
            Some("Permission denied: Approval policy denial".into()),
        );
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let rows = joined(&linear_text(&timeline, &runtime, &cfg, 0, now()));

        assert!(
            rows.iter()
                .any(|row| row.starts_with("[error] Edit failed")),
            "{rows:?}"
        );
        assert!(
            !rows.iter().any(|row| row.contains("Edited")),
            "the pre-fix word must be gone, not merely joined: {rows:?}"
        );
        assert!(
            !rows.iter().any(|row| row.contains("apply_patch")),
            "a spoken row must not carry the wire identifier: {rows:?}"
        );
    }

    /// The other half of the class spoken aloud: a search that did not run
    /// cannot be announced as one that did (bc#8998).
    #[test]
    fn a_search_that_failed_is_spoken_as_a_failure() {
        let mut timeline = TimelineStore::new();
        timeline.begin_tool_call("t1", "search");
        timeline.finish_tool_call("t1", ToolStatus::Error, Some("index unavailable".into()));
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let rows = joined(&linear_text(&timeline, &runtime, &cfg, 0, now()));

        assert!(
            rows.iter()
                .any(|row| row.starts_with("[error] Search failed")),
            "{rows:?}"
        );
        assert!(!rows.iter().any(|row| row.contains("Searched")), "{rows:?}");
    }

    /// The positive control for both: a call that DID happen is still spoken
    /// in the past tense, so the two tests above cannot pass by refusing every
    /// completed row.
    #[test]
    fn an_edit_that_happened_is_still_spoken_as_an_edit() {
        let mut timeline = TimelineStore::new();
        timeline.begin_tool_call("t1", "apply_patch");
        timeline.finish_tool_call("t1", ToolStatus::Ok, Some("1 file changed".into()));
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let rows = joined(&linear_text(&timeline, &runtime, &cfg, 0, now()));

        assert!(
            rows.iter().any(|row| row.starts_with("[tool] Edited")),
            "{rows:?}"
        );
        assert!(!rows.iter().any(|row| row.contains("failed")), "{rows:?}");
    }

    #[test]
    fn snapshot_linear_layout() {
        let mut timeline = TimelineStore::new();
        timeline.append_message(MessageRole::User, "Add a hello function.");
        timeline.append_message(MessageRole::Assistant, "Done. Added hello().");
        let runtime = RuntimeStore::new();
        let cfg = RenderConfig::resolve(false, "auto", AgentMode::default(), true);
        let mut term = terminal(60, 14);
        term.draw(|f| {
            render_linear(
                f,
                f.area(),
                &timeline,
                &runtime,
                &cfg,
                0,
                &TranscriptCache::new(),
                0,
                now(),
                false,
            );
        })
        .unwrap();
        insta::assert_snapshot!(term.backend());
    }
}
