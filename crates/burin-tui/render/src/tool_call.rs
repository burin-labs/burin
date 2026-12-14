//! Tool-call rendering -> ratatui [`Line`]/[`Text`] (`#1371`, part of epic
//! `#1364`).
//!
//! Pure, allocation-only rendering of agent tool calls. Functions here take
//! small, stable *view* structs ([`ToolCallView`]) rather than the engine's
//! own tool-call types, so the `render` crate stays free of the heavy
//! `engine`/harn dependency. The engine (or any caller) is responsible for
//! projecting its richer state into a [`ToolCallView`].
//!
//! This is a Rust port of the TUI's tool-call components:
//! - `tui/src/components/tool-call/compact-row.tsx`
//! - `tui/src/components/tool-call/verbose-row.tsx`
//! - `tui/src/components/tool-call/result-preview.tsx`
//! - `tui/src/components/tool-call/status-glyph.tsx`
//! - `tui/src/util/status-glyphs.ts`
//!
//! Parity notes / deviations from the TS source:
//! - Status glyphs + colors now come from the canonical [`RenderConfig`]
//!   ([`crate::glyphs`] + [`crate::theme`], ported from `status-glyphs.ts` /
//!   `theme.ts` in `#1422`), replacing the earlier `#1371` 4-glyph subset and
//!   the bare `emoji: bool` flag. The render `ToolStatus` maps onto the
//!   canonical concepts: `Ok -> status.ok` (`✓`/`OK`), `Error -> status.fail`
//!   (`✕`/`X`), `Pending -> status.pending` (`◌`/`...`), `Running ->
//!   status.in_progress` (`⏳`/`...`). Colors route through the palette:
//!   error = `danger`, running = `warning`, ok = `success`, pending = `subtle`.
//! - The TS row threads a live `now` clock for spinner animation + durations;
//!   that lives in the engine/app layer, not here. These functions are pure
//!   snapshots of a single view.

use std::time::Duration;

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

use burin_tui_state::ToolAuthorization;
use burin_tui_widgets::dim_style_with;

use crate::diff_preview::styled_unified_diff_line;
use crate::glyphs::GlyphConcept;
use crate::RenderConfig;

/// Lifecycle status of a tool call, mirroring the in-flight/terminal split the
/// TS `ToolCallStatus` collapses for display.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum ToolStatus {
    /// Queued/parsing — not yet executing. Renders dim.
    #[default]
    Pending,
    /// The person must answer an approval before execution can continue.
    AwaitingApproval,
    /// Executing now. Renders yellow.
    Running,
    /// Completed successfully. Renders green.
    Ok,
    /// Failed. Renders red.
    Error,
    /// Stopped by the person before it reported an outcome. Renders as a
    /// warning: it neither succeeded nor failed.
    Interrupted,
}

impl ToolStatus {
    /// `true` once the call has reached a terminal display state.
    /// Used to gate the past-tense verb flip and the completion duration suffix.
    pub fn is_terminal_display(self) -> bool {
        matches!(
            self,
            ToolStatus::Ok | ToolStatus::Error | ToolStatus::Interrupted
        )
    }
}

/// A small, stable projection of a tool call for rendering. Callers (the
/// engine) build this from their own richer state; `render` never depends on
/// those heavier types.
#[derive(Clone, Debug, Default)]
pub struct ToolCallView {
    /// Tool name, e.g. `read`, `run`, `edit`.
    pub name: String,
    /// Lifecycle status.
    pub status: ToolStatus,
    /// Compact input/result summary (TS `rowSummaryForCall`). Shown dim after
    /// the name in the compact row; multi-line values are laid out by
    /// [`compact_block`].
    pub summary: Option<String>,
    /// Raw input preview (TS verbose-row `input:` line). Shown in the verbose
    /// block.
    pub input_preview: Option<String>,
    /// The model's stated purpose, kept separately from the inspectable input.
    pub purpose: Option<String>,
    /// Raw output preview (TS verbose-row `output:` line + expanded body).
    /// Shown in the verbose block, line-clipped.
    pub output_preview: Option<String>,
    /// Displayable lines in the full result, independent of the bounded preview.
    pub output_line_count: Option<usize>,
    /// Retained detail, usually a unified diff or an opaque recorded result.
    /// Expanded transcript cards keep it available for inspection.
    pub detail_preview: Option<String>,
    /// Optional on-disk full result metadata for large outputs.
    pub output_spool: Option<ToolResultSpoolView>,
    /// User-pinned expanded row state from interactive `/expand`.
    pub expanded: bool,
    /// User-pinned peeked-diff state from interactive `/peek`. When set, the
    /// verbose block renders the full unified diff (subject only to the larger
    /// peek cap + pager handoff) instead of the bounded verbose preview.
    pub peeked: bool,
    /// Wall-clock duration of the call once it has finished, when known. Drives
    /// the dimmed ` · {duration}` suffix on a completed row (Codex `exec_cell`
    /// pattern). `None` while the call is still in flight, or when the timing
    /// was not captured.
    pub duration: Option<Duration>,
    /// How this call came to be allowed to run, when anything allowed it.
    /// Rendered as a trailing aside on the row itself so the fact survives at
    /// every density, including the one that folds the separate approval row
    /// away.
    pub authorization: Option<ToolAuthorization>,
}

impl ToolCallView {
    /// Convenience constructor for a name + status with no previews.
    pub fn new(name: impl Into<String>, status: ToolStatus) -> Self {
        Self {
            name: name.into(),
            status,
            summary: None,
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
        }
    }
}

/// Render-side projection of a spooled full tool result.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ToolResultSpoolView {
    /// Project-relative path shown in the transcript.
    pub path: String,
    /// Raw byte length of the spooled payload.
    pub byte_len: usize,
    /// Line count of the spooled payload.
    pub line_count: usize,
}

/// The canonical glyph concept for a status, mapping the render-side
/// in-flight/terminal split onto `status-glyphs.ts`: ok/fail/pending and the
/// `in_progress` running state.
fn status_concept(status: ToolStatus) -> GlyphConcept {
    match status {
        ToolStatus::Ok => GlyphConcept::StatusOk,
        ToolStatus::Error => GlyphConcept::StatusFail,
        ToolStatus::Pending | ToolStatus::AwaitingApproval => GlyphConcept::StatusPending,
        ToolStatus::Running => GlyphConcept::StatusInProgress,
        ToolStatus::Interrupted => GlyphConcept::StatusWarning,
    }
}

/// Color for a status glyph + its row, routed through the palette (TS
/// `useThemePalette`): error = `danger`, running = `warning`, ok = `success`,
/// pending = `subtle` (dim).
fn status_style(status: ToolStatus, config: &RenderConfig) -> Style {
    match status {
        ToolStatus::Pending => dim_style_with(config.palette.subtle),
        ToolStatus::AwaitingApproval => Style::default().fg(config.palette.warning),
        ToolStatus::Running => Style::default().fg(config.palette.warning),
        ToolStatus::Ok => Style::default().fg(config.palette.success),
        ToolStatus::Error => Style::default().fg(config.palette.danger),
        ToolStatus::Interrupted => Style::default().fg(config.palette.warning),
    }
}

/// Render the status glyph as a styled [`Span`] (TS `statusGlyph` + theme
/// color). The glyph + ASCII-fallback come from the canonical dictionary on
/// `config.glyphs`; the color from `config.palette`.
pub fn status_glyph(status: ToolStatus, config: &RenderConfig) -> Span<'static> {
    Span::styled(
        config.glyphs.get(status_concept(status)),
        status_style(status, config),
    )
}

/// The display label for a tool row: the semantic verb in the form matching
/// the call's OUTCOME (present while `Pending`/`Running`, past on `Ok`, and a
/// failed form on `Error`), falling back to the humanized tool name when no
/// verb is known.
///
/// The outcome, not the lifecycle, is what the word may claim. Past tense on
/// `Error` is what made a refused edit render `Edited` beside the failure
/// glyph, so a reader scanning the transcript counted an unchanged file as
/// changed (bc#9003).
///
/// The verb table itself lives in [`burin_tui_state::tool_vocabulary`], the one
/// owner of how a tool is named to a person. A second copy here would let the
/// transcript row and the progress line drift into two vocabularies for one
/// runtime fact, which is exactly the defect bc#8753 reports.
pub fn action_label(name: &str, status: ToolStatus) -> String {
    if status == ToolStatus::AwaitingApproval {
        return burin_tui_util::localization::translate("Awaiting approval").to_string();
    }
    let label = burin_tui_state::action_label(name, action_outcome(status));
    burin_tui_util::localization::translate(&label).to_owned()
}

/// The render-side status mapped onto the three things wording can claim.
///
/// The render crate keeps its own four-state `ToolStatus`, so this is the one
/// place that decides which of them may say a call acted.
pub(crate) fn action_outcome(status: ToolStatus) -> burin_tui_state::ActionOutcome {
    match status {
        ToolStatus::Pending | ToolStatus::AwaitingApproval | ToolStatus::Running => {
            burin_tui_state::ActionOutcome::InFlight
        }
        ToolStatus::Ok => burin_tui_state::ActionOutcome::Succeeded,
        ToolStatus::Error => burin_tui_state::ActionOutcome::Failed,
        ToolStatus::Interrupted => burin_tui_state::ActionOutcome::Interrupted,
    }
}

/// Format a per-action wall-clock duration compactly for the dimmed completion
/// suffix (Codex `fmt_elapsed_compact`-style): sub-second as `0.4s`, seconds as
/// `12s`, and `M:SS` at or above a minute.
pub fn format_action_duration(duration: Duration) -> String {
    let total_secs = duration.as_secs();
    if total_secs == 0 {
        // Sub-second: one decimal place, e.g. `0.4s`. A zero-duration call still
        // reads as `0.0s` rather than vanishing.
        let secs = duration.as_secs_f64();
        return format!("{secs:.1}s");
    }
    if total_secs < 60 {
        return format!("{total_secs}s");
    }
    let minutes = total_secs / 60;
    let seconds = total_secs % 60;
    format!("{minutes}:{seconds:02}")
}

/// Tools whose consecutive compact rows collapse into one "Explored"
/// transcript line (burin#5349).
///
/// Deprecated spelling kept for callers outside this crate. The classification
/// itself belongs to the transcript model, not to a renderer, and lives in
/// [`burin_tui_state::is_exploration_tool`]; a second copy here would let the
/// two renderers disagree about what counts as exploration.
pub fn is_transcript_read_only_tool(name: &str) -> bool {
    burin_tui_state::is_exploration_tool(name)
}

/// Compact one-line row:
/// `<glyph> <bold action-label>[ · <dim summary>][ · <dim duration>]`.
///
/// Mirrors `CompactToolCallRow` plus the Codex `exec_cell` verb flip: the bold
/// token is the semantic action verb in present tense while the call is in
/// flight and past tense once it completes (`Reading`->`Read`), falling back to
/// the raw tool name for unknown tools. A completed row carries a dimmed
/// ` · {duration}` suffix when the wall-clock timing is known. The summary stays
/// `subtle`, joined with ` · `, and a failed call renders the label in `danger`.
///
/// Multi-line summaries must go through [`compact_block`] — a ratatui [`Line`]
/// cannot host embedded newlines without gluing numbered source onto itself.
pub fn compact_row(view: &ToolCallView, config: &RenderConfig) -> Line<'static> {
    let mut spans = Vec::with_capacity(6);
    spans.push(status_glyph(view.status, config));
    spans.push(Span::raw(" "));

    // Label is bold; failed calls render it in `danger` to match the TS
    // `lineColor = theme.danger` on error.
    let mut label_style = Style::default().add_modifier(Modifier::BOLD);
    if view.status == ToolStatus::Error {
        label_style = label_style.fg(config.palette.danger);
    }
    spans.push(Span::styled(
        action_label(&view.name, view.status),
        label_style,
    ));

    if let Some(summary) = view.summary.as_deref() {
        if !summary.is_empty() {
            spans.push(Span::styled(" ", dim_style_with(config.palette.subtle)));
            spans.push(Span::styled(
                summary.to_string(),
                dim_style_with(config.palette.subtle),
            ));
        }
    }

    // Completed rows carry a dimmed duration suffix (Codex-style),
    // only once the call has finished and timing is known.
    if view.status.is_terminal_display() {
        if let Some(duration) = view.duration {
            spans.push(Span::styled(", ", dim_style_with(config.palette.subtle)));
            spans.push(Span::styled(
                format_action_duration(duration),
                dim_style_with(config.palette.subtle),
            ));
        }
    }

    // The authorisation is the last thing on the row, dimmed, because it is an
    // aside rather than part of what happened. It is on the ROW and not in a
    // separate notice so that folding notices away at the quietest density
    // cannot take with it the fact that a person agreed to this (bc#8751).
    if let Some(marker) = view.authorization.and_then(|authorization| {
        burin_tui_state::authorization_marker(authorization, config.density)
    }) {
        spans.push(Span::styled(", ", dim_style_with(config.palette.subtle)));
        spans.push(Span::styled(
            marker.to_string(),
            dim_style_with(config.palette.subtle),
        ));
    }

    Line::from(spans)
}

/// The collapsed transcript row for one tool call: a single line at every
/// output size (burin#5349 laid multi-line results out under the row; they now
/// wait for `/expand` or the Full density).
///
/// `<glyph> <verb> · <target> · <extent>` with the duration right-aligned in
/// `width` cells. Only the glyph and a failed verb carry colour; everything
/// after the verb is dim metadata.
pub fn compact_block(view: &ToolCallView, config: &RenderConfig, width: usize) -> Text<'static> {
    Text::from(vec![collapsed_row(view, config, width)])
}

/// One line for one tool call, duration right-aligned in `width` cells.
pub fn collapsed_row(view: &ToolCallView, config: &RenderConfig, width: usize) -> Line<'static> {
    let dim = dim_style_with(config.palette.subtle);
    let (target, extent) = row_parts(view);
    let label = action_label(&view.name, view.status);
    let duration = view
        .status
        .is_terminal_display()
        .then_some(view.duration)
        .flatten()
        .map(format_action_duration);
    let marker = view
        .authorization
        .and_then(|authorization| {
            burin_tui_state::authorization_marker(authorization, config.density)
        })
        .map(str::to_string);

    // The verb, the marker and the duration always fit. The target gives way
    // first, down to MIN_TARGET_CELLS, then the extent takes what is left.
    let separator = ", ";
    const SEPARATOR_CELLS: usize = 2;
    let cells = |text: &str| UnicodeWidthStr::width(text);
    let fixed = 2
        + cells(label.as_str())
        + marker.as_deref().map_or(0, |m| SEPARATOR_CELLS + cells(m))
        + duration.as_deref().map_or(0, |d| 2 + d.len());
    let mut room = width.saturating_sub(fixed);
    let extent_cells = extent.as_deref().map_or(0, |e| SEPARATOR_CELLS + cells(e));
    let target = target.map(|target| {
        let fit = room
            .saturating_sub(extent_cells + SEPARATOR_CELLS)
            .max(MIN_TARGET_CELLS);
        let target = shorten_target(&target, fit);
        room = room.saturating_sub(SEPARATOR_CELLS + cells(&target));
        target
    });
    let extent = extent.map(|extent| {
        truncate_cells(
            &extent,
            room.saturating_sub(SEPARATOR_CELLS).max(MIN_TARGET_CELLS),
        )
    });

    let mut label_style = Style::default().add_modifier(Modifier::BOLD);
    if view.status == ToolStatus::Error {
        label_style = label_style.fg(config.palette.danger);
    }
    let mut spans = vec![
        status_glyph(view.status, config),
        Span::raw(" "),
        Span::styled(label, label_style),
    ];
    for (index, part) in [target, extent, marker].into_iter().flatten().enumerate() {
        // The verb and what it touched read as one phrase; later facts are asides.
        spans.push(Span::styled(if index == 0 { " " } else { separator }, dim));
        spans.push(Span::styled(part, dim));
    }
    if let Some(duration) = duration {
        let used: usize = spans
            .iter()
            .map(|span| UnicodeWidthStr::width(span.content.as_ref()))
            .sum();
        let pad = width.saturating_sub(used + duration.len()).max(2);
        spans.push(Span::raw(" ".repeat(pad)));
        spans.push(Span::styled(duration, dim));
    }
    Line::from(spans)
}

/// The narrowest a target is squeezed to before the row is allowed to wrap.
const MIN_TARGET_CELLS: usize = 16;

/// What the call touched, and how much came back.
///
/// The target is the call's input (a path, a query, a command). The extent is
/// a diff's `+added -removed`, an exploration call's line count, or the first
/// line another call returned. Neither is ever the result body itself.
pub(crate) fn row_parts(view: &ToolCallView) -> (Option<String>, Option<String>) {
    let first_line = |text: &str| {
        text.lines()
            .map(str::trim)
            .find(|line| !line.is_empty())
            .map(str::to_string)
    };
    // Only the input names a target. A row without one (a replayed call whose
    // arguments were not kept) says what came back instead of guessing.
    let target = if view.name == "run" {
        view.purpose
            .as_deref()
            .filter(|purpose| !purpose.is_empty())
            .map(|purpose| {
                let program = view
                    .input_preview
                    .as_deref()
                    .and_then(|input| input.split_whitespace().next())
                    .filter(|word| {
                        word.chars()
                            .all(|c| c.is_ascii_alphanumeric() || "_./-".contains(c))
                    })
                    .and_then(|word| word.rsplit('/').next());
                match program {
                    Some(program) => format!("{program} command: {purpose}"),
                    None => format!("command: {purpose}"),
                }
            })
            .or_else(|| view.input_preview.as_deref().and_then(first_line))
    } else {
        view.input_preview.as_deref().and_then(first_line)
    };
    if view.name == "run" && view.status == ToolStatus::Ok {
        let extent = view.output_preview.as_deref().and_then(|output| {
            output
                .lines()
                .map(str::trim)
                .filter(|line| !line.is_empty())
                .find_map(|line| {
                    if line.eq_ignore_ascii_case("exit 0") {
                        None
                    } else if line
                        .get(..8)
                        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("exit 0, "))
                    {
                        line.get(8..).map(str::to_string)
                    } else {
                        Some(line.to_string())
                    }
                })
        });
        return (target, extent);
    }
    // A stopped call's proposed diff says what it meant to do, not what it did.
    // Its outcome (applied, not applied, may have taken effect) is the extent.
    if view.status == ToolStatus::Interrupted {
        if let Some(outcome) = view.output_preview.as_deref().and_then(first_line) {
            return (target, Some(outcome));
        }
    }
    if let Some(diff) = view
        .detail_preview
        .as_deref()
        .filter(|detail| crate::diff_preview::looks_like_unified_diff(detail))
    {
        return (target, Some(diff_extent(diff)));
    }
    let body = view
        .output_preview
        .as_deref()
        .map(display_output_lines)
        .unwrap_or_default();
    let first = body
        .iter()
        .map(|line| line.trim())
        .find(|line| !line.is_empty())
        .map(|line| truncate_cells(line, 60));
    // A failure always says why. A read says how much came back. Anything
    // else says the first thing it returned, unless that only repeats the
    // verb (`Edited`) or the target.
    let total = view
        .output_line_count
        .or_else(|| view.output_spool.as_ref().map(|spool| spool.line_count));
    // A one-line summary already carries its extent, such as a match count.
    let body_preview = body.iter().filter(|line| !line.trim().is_empty()).count() > 1;
    let counted = !matches!(view.status, ToolStatus::Error | ToolStatus::Interrupted)
        && burin_tui_state::is_exploration_tool(&view.name)
        && (body_preview || view.output_spool.is_some());
    let extent = if counted {
        total.map(format_line_count)
    } else {
        let label = action_label(&view.name, view.status);
        first.filter(|line| {
            Some(line) != target.as_ref()
                && !line
                    .trim_end_matches(['.', '!', ':'])
                    .eq_ignore_ascii_case(&label)
        })
    };
    let extent = extent.or_else(|| {
        // An evicted or otherwise body-less row keeps whatever summary it has.
        view.summary
            .as_deref()
            .map(display_output_lines)
            .and_then(|lines| {
                lines
                    .iter()
                    .map(|line| line.trim())
                    .find(|line| !line.is_empty())
                    .map(|line| truncate_cells(line, 60))
            })
            .filter(|line| Some(line) != target.as_ref())
    });
    (target, extent)
}

/// `+added -removed` for a unified diff, counting body lines only.
fn diff_extent(diff: &str) -> String {
    let (mut added, mut removed) = (0usize, 0usize);
    for line in diff.lines() {
        if line.starts_with('+') && !line.starts_with("+++") {
            added += 1;
        } else if line.starts_with('-') && !line.starts_with("---") {
            removed += 1;
        }
    }
    format!("+{added} \u{2212}{removed}")
}

/// The lines of a tool result a person reads.
///
/// Harn frames the observation it hands the model: `[result of look]` before
/// it, `[end of look result]` after it, and a `Content hash:` line that a later
/// edit quotes back. That framing is for the model; the transcript drops it
/// here, the one place a result body is laid out for display.
pub fn display_output_lines(output: &str) -> Vec<&str> {
    let mut lines: Vec<&str> = output.split('\n').collect();
    while lines.first().is_some_and(|line| is_model_framing(line)) {
        lines.remove(0);
    }
    while lines
        .last()
        .is_some_and(|line| line.trim().is_empty() || is_model_framing(line))
    {
        lines.pop();
    }
    lines
}

/// Measure the full display body before a caller bounds its retained preview.
pub fn tool_output_line_count(output: &str) -> usize {
    display_output_lines(output)
        .iter()
        .filter(|line| !line.trim().is_empty())
        .count()
}

fn is_model_framing(line: &str) -> bool {
    let line = line.trim();
    (line.starts_with("[result of ") && line.ends_with(']'))
        || (line.starts_with("[end of ") && line.ends_with(" result]"))
        || line.starts_with("Content hash: ")
}

/// Keep the end of a path-like target (the file name is the part a person
/// scans for) and the start of anything else.
fn shorten_target(target: &str, cells: usize) -> String {
    if UnicodeWidthStr::width(target) <= cells {
        return target.to_string();
    }
    if target.contains('/') && !target.contains(' ') {
        let keep: String = target
            .chars()
            .rev()
            .scan(0usize, |used, ch| {
                *used += UnicodeWidthChar::width(ch).unwrap_or(0);
                (*used < cells).then_some(ch)
            })
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        return format!("\u{2026}{keep}");
    }
    truncate_cells(target, cells)
}

fn truncate_cells(text: &str, cells: usize) -> String {
    if UnicodeWidthStr::width(text) <= cells {
        return text.to_string();
    }
    let mut used = 0usize;
    let mut out = String::new();
    for ch in text.chars() {
        let w = UnicodeWidthChar::width(ch).unwrap_or(0);
        if used + w + 1 > cells {
            break;
        }
        used += w;
        out.push(ch);
    }
    out.push('\u{2026}');
    out
}

/// One compact transcript line for a consecutive run of read-only tool calls.
///
/// Example: `✓ Explored · look Package.swift · look Sources/App.swift · bundle`.
/// Individual multi-line previews stay available via `/expand`; this projection
/// only collapses the default compact noise.
pub fn coalesced_read_row(
    views: &[ToolCallView],
    config: &RenderConfig,
    width: usize,
) -> Line<'static> {
    debug_assert!(!views.is_empty());
    let status = coalesced_read_status(views);
    let mut spans = Vec::with_capacity(4 + views.len() * 2);
    spans.push(status_glyph(status, config));
    spans.push(Span::raw(" "));

    let mut label_style = Style::default().add_modifier(Modifier::BOLD);
    if status == ToolStatus::Error {
        label_style = label_style.fg(config.palette.danger);
    }
    let label = activity_fold_label(
        views.iter().map(|view| view.name.as_str()),
        matches!(
            status,
            ToolStatus::Pending | ToolStatus::AwaitingApproval | ToolStatus::Running
        ),
    );
    spans.push(Span::styled(label, label_style));

    // One line: name what fits, then count the rest.
    let pieces: Vec<String> = views
        .iter()
        .map(coalesced_read_piece)
        .filter(|piece| !piece.is_empty())
        .collect();
    let pieces: Vec<String> = pieces
        .iter()
        .map(|piece| truncate_cells(piece, 48))
        .collect();
    let cost = |piece: &String| 3 + UnicodeWidthStr::width(piece.as_str());
    let head = 2 + UnicodeWidthStr::width(label);
    let everything = head + pieces.iter().map(cost).sum::<usize>();
    // Reserve room for the `+N more` tail only when not everything fits.
    let mut used = if everything <= width { head } else { head + 12 };
    let mut shown = 0usize;
    for piece in pieces.iter().cloned() {
        let cost = cost(&piece);
        if shown > 0 && used + cost > width {
            break;
        }
        used += cost;
        // The verb and its first piece read as one phrase; later pieces are asides.
        let separator = if shown == 0 { " " } else { ", " };
        shown += 1;
        spans.push(Span::styled(
            separator,
            dim_style_with(config.palette.subtle),
        ));
        spans.push(Span::styled(piece, dim_style_with(config.palette.subtle)));
    }
    if shown < pieces.len() {
        spans.push(Span::styled(
            burin_tui_util::localized_format!(", +{} more", pieces.len() - shown),
            dim_style_with(config.palette.subtle),
        ));
    }

    push_group_authorization(&mut spans, views, config);
    Line::from(spans)
}

/// The same trailing aside the single-call row carries, for a folded run.
///
/// Without it the marker disappears at exactly the densities that fold, which
/// are the quiet ones the fact was moved onto the row to survive.
fn push_group_authorization(
    spans: &mut Vec<Span<'static>>,
    views: &[ToolCallView],
    config: &RenderConfig,
) {
    let Some(marker) = burin_tui_state::group_authorization_marker(
        views.iter().map(|view| view.authorization),
        config.density,
    ) else {
        return;
    };
    spans.push(Span::styled(", ", dim_style_with(config.palette.subtle)));
    spans.push(Span::styled(
        marker.to_string(),
        dim_style_with(config.palette.subtle),
    ));
}

/// One compact transcript line for a run of calls folded by tool name.
///
/// Example: `\u{2713} Read 7 files`. Unlike the exploration row, this does not
/// list what each call touched: a run folded by name has no shared subject to
/// name, and seven paths on one line is the noise the fold exists to remove.
///
/// The count is said in words rather than as a `\u{d7}7` multiplier (bc#8753).
/// A multiplier beside an hourglass reads as a rendering artefact, and a screen
/// reader has no way to convey it; `Running 2 commands` is the same fact in the
/// vocabulary the rest of the transcript already uses.
pub fn named_group_row(views: &[ToolCallView], config: &RenderConfig) -> Line<'static> {
    debug_assert!(views.len() > 1);
    let status = coalesced_read_status(views);
    let mut label_style = Style::default().add_modifier(Modifier::BOLD);
    if status == ToolStatus::Error {
        label_style = label_style.fg(config.palette.danger);
    }
    // Label and count clause come from the shared vocabulary together, so a
    // failed fold reads `Edit failed, 3 files` rather than gluing a count onto
    // a clause (bc#9003).
    let phrase = views
        .first()
        .map(|view| {
            burin_tui_state::group_phrase(&view.name, action_outcome(status), views.len(), |text| {
                burin_tui_util::localization::translate(text).to_owned()
            })
        })
        .unwrap_or_else(|| burin_tui_state::GroupPhrase {
            label: burin_tui_util::localization::translate("Tool").to_string(),
            count_clause: burin_tui_util::localized_format!(" {} calls", views.len()),
        });
    let mut spans = vec![
        status_glyph(status, config),
        Span::raw(" "),
        Span::styled(phrase.label, label_style),
        Span::styled(phrase.count_clause, dim_style_with(config.palette.subtle)),
    ];
    push_group_authorization(&mut spans, views, config);
    Line::from(spans)
}

fn coalesced_read_status(views: &[ToolCallView]) -> ToolStatus {
    if views.iter().any(|view| view.status == ToolStatus::Error) {
        ToolStatus::Error
    } else if views
        .iter()
        .any(|view| view.status == ToolStatus::Interrupted)
    {
        ToolStatus::Interrupted
    } else if views.iter().any(|view| {
        matches!(
            view.status,
            ToolStatus::Pending | ToolStatus::AwaitingApproval | ToolStatus::Running
        )
    }) {
        ToolStatus::Running
    } else {
        ToolStatus::Ok
    }
}

/// `Explored` when every folded call only looked around; `Worked` once a
/// command or other routine work is in the fold, so a run of commands is never
/// announced as reading. Both renderers read the label here.
pub fn activity_fold_label<'a>(
    mut names: impl Iterator<Item = &'a str>,
    running: bool,
) -> &'static str {
    let explored_only = names.all(burin_tui_state::is_exploration_tool);
    burin_tui_util::localization::translate(match (explored_only, running) {
        (true, true) => "Exploring",
        (true, false) => "Explored",
        (false, true) => "Working",
        (false, false) => "Worked",
    })
}

fn coalesced_read_piece(view: &ToolCallView) -> String {
    let detail = view
        .input_preview
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .or_else(|| {
            view.summary
                .as_deref()
                .map(str::trim)
                .filter(|value| !value.is_empty() && !value.contains('\n'))
        });
    // The piece names WHAT the call touched. The tool name is a prefix only
    // when the detail does not already carry it — `bundle · bundle` says the
    // same word twice and describes nothing.
    match detail {
        Some(detail) if view.name == "bundle" => detail.to_string(),
        Some(detail) if detail_repeats_tool_name(detail, &view.name) => detail.to_string(),
        Some(detail) => format!("{} {detail}", view.name),
        None => view.name.clone(),
    }
}

/// True when a summary already opens with the tool's own name, so prefixing it
/// again would render the name twice.
fn detail_repeats_tool_name(detail: &str, name: &str) -> bool {
    let detail = detail.trim();
    let name = name.trim();
    if name.is_empty() {
        return false;
    }
    if !detail
        .to_ascii_lowercase()
        .starts_with(&name.to_ascii_lowercase())
    {
        return false;
    }
    // Only a whole-word match repeats: `search` must not swallow `searchpath`.
    detail[name.len()..]
        .chars()
        .next()
        .is_none_or(|next| !next.is_alphanumeric() && next != '_')
}

/// The expanded view of one tool call: the collapsed row, one dim line of
/// metadata, then the diff and the result body in a gutter so the body can
/// never be mistaken for the metadata above it.
///
/// Numbered file lines (`12\tfn main()`) get a dim, right-aligned line-number
/// column. The body is clipped; the full result is one `/expand open` away.
pub fn verbose_block(view: &ToolCallView, config: &RenderConfig, width: usize) -> Text<'static> {
    /// Max body lines inline. The full body is the pager's job.
    const VERBOSE_OUTPUT_MAX_LINES: usize = 20;
    /// A pinned `/peek` shows more of the diff, still bounded.
    const PEEKED_DIFF_MAX_LINES: usize = 200;
    const GUTTER: &str = "  \u{2502} ";

    let dim = dim_style_with(config.palette.subtle);
    let muted = Style::default().fg(config.palette.muted);
    let mut lines = vec![collapsed_row(view, config, width)];

    let (target, _) = row_parts(view);
    let mut meta: Vec<String> = Vec::new();
    if let Some(input) = view.input_preview.as_deref().map(str::trim) {
        if !input.is_empty() && Some(input) != target.as_deref() {
            meta.push(input.replace('\n', " "));
        }
    }
    if let Some(spool) = view.output_spool.as_ref() {
        meta.push(burin_tui_util::localized_format!(
            "full output: {} ({}, {})",
            spool.path,
            format_line_count(spool.line_count),
            format_byte_count(spool.byte_len)
        ));
    }
    if !meta.is_empty() {
        lines.push(Line::from(Span::styled(
            format!("  {}", meta.join(", ")),
            dim,
        )));
    }

    let clipped_footer = |hidden: usize, hint: &str| {
        let overflow = if hidden == 1 {
            burin_tui_util::localized_format!(
                "… {hidden} more line{hint}",
                hidden = hidden,
                hint = hint
            )
        } else {
            burin_tui_util::localized_format!(
                "… {hidden} more lines{hint}",
                hidden = hidden,
                hint = hint
            )
        };
        Line::from(vec![Span::styled(GUTTER, dim), Span::styled(overflow, dim)])
    };

    if let Some(detail) = view.detail_preview.as_deref().filter(|d| !d.is_empty()) {
        let max = if view.peeked {
            PEEKED_DIFF_MAX_LINES
        } else {
            VERBOSE_OUTPUT_MAX_LINES
        };
        let all: Vec<&str> = detail.split('\n').collect();
        for raw in all.iter().take(max) {
            lines.push(styled_unified_diff_line(raw, GUTTER, config));
        }
        let hidden = all.len().saturating_sub(max);
        if hidden > 0 {
            let hint = if view.peeked {
                burin_tui_util::localization::translate(" \u{2014} /peek open shows the full diff")
            } else {
                ""
            };
            lines.push(clipped_footer(hidden, hint));
        }
    }

    // A one-line result the header already shows, or the bare confirmation
    // under a diff, adds nothing to the expanded view.
    let (_, extent) = row_parts(view);
    let has_diff = view
        .detail_preview
        .as_deref()
        .is_some_and(|d| !d.is_empty());
    if let Some(output) = view.output_preview.as_deref() {
        let body = display_output_lines(output);
        let repeats_header =
            body.len() == 1 && (has_diff || extent.as_deref() == Some(body[0].trim()));
        let body = if repeats_header { Vec::new() } else { body };
        for raw in body.iter().take(VERBOSE_OUTPUT_MAX_LINES) {
            let mut spans = vec![Span::styled(GUTTER, dim)];
            match numbered_line(raw) {
                Some((number, content)) => {
                    spans.push(Span::styled(format!("{number:>4}  "), dim));
                    spans.push(Span::styled(content.to_string(), muted));
                }
                None => spans.push(Span::styled(
                    if raw.is_empty() { " " } else { raw }.to_string(),
                    muted,
                )),
            }
            lines.push(Line::from(spans));
        }
        let hidden = body.len().saturating_sub(VERBOSE_OUTPUT_MAX_LINES);
        if hidden > 0 {
            lines.push(clipped_footer(hidden, ""));
        }
    }

    Text::from(lines)
}

/// A numbered file line as the read tools emit it: digits, a tab, the text.
fn numbered_line(raw: &str) -> Option<(&str, &str)> {
    let trimmed = raw.trim_start();
    let (number, content) = trimmed.split_once('\t')?;
    (!number.is_empty() && number.bytes().all(|b| b.is_ascii_digit())).then_some((number, content))
}

fn format_line_count(line_count: usize) -> String {
    if line_count == 1 {
        burin_tui_util::localized_format!("{line_count} line", line_count = line_count)
    } else {
        burin_tui_util::localized_format!("{line_count} lines", line_count = line_count)
    }
}

fn format_byte_count(byte_len: usize) -> String {
    // Shared formatter owns unit promotion; this surface labels binary units.
    burin_tui_util::format::format_bytes(byte_len as u64)
        .replace(" KB", " KiB")
        .replace(" MB", " MiB")
        .replace(" GB", " GiB")
}

/// Render an output blob as a [`Text`], clipped to at most `max_lines` body
/// lines with a dim `… N more lines` footer when truncated.
///
/// Mirrors `ExpandedToolCallBody` / `clipLines`: keep the head, drop the rest,
/// and tell the user how much is hidden. Each kept line is rendered as muted
/// text; empty lines become a single space so the [`Paragraph`] doesn't
/// collapse them. `max_lines == 0` shows only the footer.
pub fn result_preview(output: &str, max_lines: usize, config: &RenderConfig) -> Text<'static> {
    let muted = Style::default().fg(config.palette.muted);
    let all: Vec<&str> = output.split('\n').collect();
    let total = all.len();

    let mut lines: Vec<Line<'static>> = Vec::with_capacity(max_lines.min(total) + 1);
    for raw in all.iter().take(max_lines) {
        let content = if raw.is_empty() { " " } else { *raw };
        lines.push(Line::from(Span::styled(content.to_string(), muted)));
    }

    let hidden = total.saturating_sub(max_lines);
    if hidden > 0 {
        let overflow = if hidden == 1 {
            burin_tui_util::localized_format!("… {hidden} more line", hidden = hidden)
        } else {
            burin_tui_util::localized_format!("… {hidden} more lines", hidden = hidden)
        };
        lines.push(Line::from(Span::styled(
            overflow,
            dim_style_with(config.palette.subtle),
        )));
    }

    Text::from(lines)
}

#[cfg(test)]
#[path = "tool_call_tests.rs"]
mod tests;
