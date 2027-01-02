//! Post-execution edit-review pane (`#1373`, part of epic `#1364`).
//!
//! Pure rendering of the two-pane review surface: a file list on the left
//! (with discard markers) and a colored unified diff on the right (with
//! per-hunk accept/discard indicators). Consumes the on-main
//! [`burin_tui_state::review::ReviewStore`] for the staged-file set + discard
//! flags, plus a per-file [`FileDiff`] (parsed from a unified diff string) for
//! the diff body. Like the rest of `render`, no engine/harn dependency.
//!
//! This is a Rust port of the TUI's review pane:
//! - `tui/src/components/review-pane.tsx`
//! - `tui/src/components/review-pane-file-list.tsx`
//! - `tui/src/components/review-pane-diff-view.tsx`
//! - `tui/src/util/hunk-revert.ts` (the `Hunk` / `DiffStats` shapes)
//! - `tui/src/util/inline-diff-peek.ts` (the `@@ … @@` header format)
//!
//! ## Diff input: parsed unified-diff string
//! The TS review-store computes [`Hunk`]s from pre/post file snapshots via an
//! LCS diff (`computeHunks`). That diff engine lives elsewhere in the Rust
//! stack (the engine / harn scanner), so re-implementing LCS here would
//! duplicate it. Instead this module **parses a standard unified-diff string**
//! (the `@@ -a,b +c,d @@` + `+`/`-`/` ` line format harn already emits) into
//! [`FileDiff`]/[`DiffHunk`]/[`DiffLine`]. The engine projects its computed
//! hunks into that text (or passes harn's diff through verbatim); the render
//! layer owns only parsing + painting. `ReviewStore::stage_file(path,
//! hunk_count)` and the parsed hunk count line up because both come from the
//! same diff.
//!
//! Parity notes / deviations:
//! - File-list discard marker `↩` and the `A`/`D`/`M` status glyph follow
//!   `review-pane-file-list.tsx`. Status is inferred from the hunks (all-add =
//!   `A`, all-remove = `D`, else `M`) since the render layer has no
//!   originalExists/modifiedExists snapshot flags.
//! - Per-hunk header `@@ -a,b +c,d @@` + ` · ↩ marked for revert` follows
//!   `review-pane-diff-view.tsx`. Body lines are green `+` / red `-` / dim
//!   context, matching the TS `theme.info`/`theme.danger`/`theme.subtle` split.
//! - Focus highlighting (focused file / focused hunk) follows the TS `▶`
//!   caret + `theme.info` color.
//! - Folding/expansion, scrolling windows, and save/undo key handling live in
//!   the app layer; this module renders a single immutable view snapshot.

use std::ops::Range;
use std::time::Duration;

use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span, Text};
use ratatui::widgets::Paragraph;
use ratatui::Frame;
use similar::{ChangeTag, TextDiff};

use burin_tui_state::review::ReviewStore;
use burin_tui_widgets::{dim_style_with, panel};

use crate::config::RenderConfig;
use crate::gutter::{expand_tabs, DiffLineGutter};

/// One line of a diff hunk. `text` excludes the leading `+`/`-`/space marker —
/// the renderer adds it back with the right color.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiffLine {
    /// Whether this line was added, removed, or is unchanged context.
    pub kind: DiffLineKind,
    /// The line text (marker stripped).
    pub text: String,
}

/// The three kinds of unified-diff body line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiffLineKind {
    /// Unchanged context line (leading space). Rendered dim.
    Context,
    /// Added line (leading `+`). Rendered green.
    Added,
    /// Removed line (leading `-`). Rendered red.
    Removed,
}

impl DiffLine {
    /// A context line.
    pub fn context(text: impl Into<String>) -> Self {
        Self {
            kind: DiffLineKind::Context,
            text: text.into(),
        }
    }

    /// An added line.
    pub fn added(text: impl Into<String>) -> Self {
        Self {
            kind: DiffLineKind::Added,
            text: text.into(),
        }
    }

    /// A removed line.
    pub fn removed(text: impl Into<String>) -> Self {
        Self {
            kind: DiffLineKind::Removed,
            text: text.into(),
        }
    }
}

/// One diff hunk: a `@@` header range plus its body lines.
#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct DiffHunk {
    /// 1-based start line in the original file (the `-a` of `@@ -a,b +c,d @@`).
    pub old_start: usize,
    /// Line count in the original file (`b`).
    pub old_lines: usize,
    /// 1-based start line in the new file (`c`).
    pub new_start: usize,
    /// Line count in the new file (`d`).
    pub new_lines: usize,
    /// Body lines (added / removed / context), in unified-diff order.
    pub lines: Vec<DiffLine>,
}

impl DiffHunk {
    /// Format the `@@ -a,b +c,d @@` header for display.
    pub fn header(&self) -> String {
        format!(
            "@@ -{},{} +{},{} @@",
            self.old_start, self.old_lines, self.new_start, self.new_lines
        )
    }

    /// The hunk's lines in the old text, counted from zero.
    fn old_range(&self) -> Range<usize> {
        let start = self.old_start - usize::from(self.old_lines > 0);
        start..start + self.old_lines
    }

    /// The hunk's lines in the new text, counted from zero.
    fn new_range(&self) -> Range<usize> {
        let start = self.new_start - usize::from(self.new_lines > 0);
        start..start + self.new_lines
    }

    /// `(additions, deletions)` counts for this hunk.
    pub fn stats(&self) -> (usize, usize) {
        let mut adds = 0;
        let mut dels = 0;
        for line in &self.lines {
            match line.kind {
                DiffLineKind::Added => adds += 1,
                DiffLineKind::Removed => dels += 1,
                DiffLineKind::Context => {}
            }
        }
        (adds, dels)
    }
}

/// A parsed file diff: the path plus its hunks. Pair this with a
/// [`burin_tui_state::review::StagedFile`] of the same `path` (and matching
/// hunk count) for the discard flags.
#[derive(Clone, Debug, Default)]
pub struct FileDiff {
    /// Workspace-relative path (matches the `ReviewStore` key).
    pub path: String,
    /// An explicit missing old-file header proves creation, including for empty files.
    pub is_new_file: bool,
    /// The parsed hunks.
    pub hunks: Vec<DiffHunk>,
}

impl FileDiff {
    /// Parse a single-file unified diff, with optional `---`/`+++` headers.
    ///
    /// Recognized lines:
    /// - `@@ -a,b +c,d @@` (or `@@ -a +c @@` with the count omitted = 1) starts
    ///   a hunk. Trailing section text after the second `@@` is ignored.
    /// - `+`/`-`/` ` (or empty) lines are body lines for the current hunk.
    /// - `\ No newline at end of file` and any line before the first `@@` are
    ///   skipped.
    ///
    /// Malformed `@@` headers fall back to `(0,0,0,0)` rather than panicking, so
    /// a best-effort body still renders.
    pub fn parse(path: impl Into<String>, unified_diff: &str) -> Self {
        let mut hunks: Vec<DiffHunk> = Vec::new();
        let is_new_file = unified_diff
            .lines()
            .take_while(|line| !line.starts_with("@@"))
            .any(|line| line == "--- /dev/null");
        for raw in unified_diff.lines() {
            if let Some(rest) = raw.strip_prefix("@@") {
                hunks.push(parse_hunk_header(rest));
                continue;
            }
            let Some(current) = hunks.last_mut() else {
                // Lines before the first hunk header (e.g. `---`/`+++`) are skipped.
                continue;
            };
            if raw.starts_with("\\") {
                // "\ No newline at end of file" — metadata, not a body line.
                continue;
            }
            if let Some(text) = raw.strip_prefix('+') {
                current.lines.push(DiffLine::added(text));
            } else if let Some(text) = raw.strip_prefix('-') {
                current.lines.push(DiffLine::removed(text));
            } else if let Some(text) = raw.strip_prefix(' ') {
                current.lines.push(DiffLine::context(text));
            } else if raw.is_empty() {
                // A bare empty line is an empty context line.
                current.lines.push(DiffLine::context(""));
            }
        }
        Self {
            path: path.into(),
            is_new_file,
            hunks,
        }
    }

    /// The diff of two whole texts. It has at least one hunk, so that an empty
    /// file that was added or removed can be marked too.
    pub fn between(path: &str, before: &str, after: &str, is_new_file: bool) -> Self {
        let old: Vec<&str> = before.split_inclusive('\n').collect();
        let new: Vec<&str> = after.split_inclusive('\n').collect();
        let diff = TextDiff::configure()
            .timeout(Duration::from_millis(200))
            .diff_slices(&old, &new);
        let mut hunks: Vec<_> = diff
            .grouped_ops(3)
            .iter()
            .filter_map(|ops| {
                let (first, last) = (ops.first()?, ops.last()?);
                let (old_start, new_start) = (first.old_range().start, first.new_range().start);
                let old_lines = last.old_range().end - old_start;
                let new_lines = last.new_range().end - new_start;
                Some(DiffHunk {
                    old_start: old_start + usize::from(old_lines > 0),
                    old_lines,
                    new_start: new_start + usize::from(new_lines > 0),
                    new_lines,
                    lines: ops
                        .iter()
                        .flat_map(|op| diff.iter_changes(op))
                        .map(|change| {
                            let text = change.value().trim_end_matches(['\r', '\n']);
                            match change.tag() {
                                ChangeTag::Equal => DiffLine::context(text),
                                ChangeTag::Insert => DiffLine::added(text),
                                ChangeTag::Delete => DiffLine::removed(text),
                            }
                        })
                        .collect(),
                })
            })
            .collect();
        if hunks.is_empty() {
            hunks.push(DiffHunk::default());
        }
        Self {
            path: path.to_string(),
            is_new_file,
            hunks,
        }
    }

    /// `after` with the hunks in `taken_back` as they were in `before`, byte
    /// for byte. Both are the texts this diff was made from.
    pub fn without(
        &self,
        before: &str,
        after: &str,
        taken_back: impl Iterator<Item = usize>,
    ) -> String {
        let old: Vec<&str> = before.split_inclusive('\n').collect();
        let new: Vec<&str> = after.split_inclusive('\n').collect();
        let (mut text, mut kept) = (String::new(), 0);
        for hunk in taken_back.filter_map(|index| self.hunks.get(index)) {
            let range = hunk.new_range();
            text.extend(new[kept..range.start].iter().copied());
            text.extend(old[hunk.old_range()].iter().copied());
            kept = range.end;
        }
        text.extend(new[kept..].iter().copied());
        text
    }

    /// `(additions, deletions)` across all hunks.
    pub fn stats(&self) -> (usize, usize) {
        self.hunks.iter().fold((0, 0), |(a, d), hunk| {
            let (ha, hd) = hunk.stats();
            (a + ha, d + hd)
        })
    }

    /// The `A`/`D`/`M` status glyph, inferred from the hunk bodies: pure-add =
    /// `A`, pure-remove = `D`, mixed/empty = `M`. Mirrors the TS
    /// `statusGlyph` (which uses snapshot existence flags we don't have here).
    pub fn status_glyph(&self) -> char {
        let (adds, dels) = self.stats();
        match (adds, dels) {
            (a, 0) if a > 0 => 'A',
            (0, d) if d > 0 => 'D',
            _ => 'M',
        }
    }
}

/// Cursor + scroll state for the review pane. Owned by the app.
#[derive(Clone, Copy, Debug, Default)]
pub struct ReviewViewState {
    /// Index of the focused file in the (path-sorted) file list.
    pub selected_file: usize,
    /// Index of the focused hunk within the focused file.
    pub selected_hunk: usize,
    /// First body row of the focused file's diff to render (vertical scroll).
    pub scroll: usize,
    /// Opt-in structural / syntax-aware diff overlay (`#1506`). When `false`
    /// (the default), the diff body is the flat line diff. When `true`, body
    /// rows are syntax-highlighted with difftastic-style intra-line token
    /// emphasis, degrading silently to the flat diff when no grammar matches.
    /// This is a presentation toggle only — the stage/apply path is unaffected.
    pub structural: bool,
}

impl ReviewViewState {
    /// Start focused on the first file/hunk with no scroll.
    pub fn new() -> Self {
        Self::default()
    }
}

/// Render the review pane into `area`: file list (left ~40%) + diff view
/// (right ~60%), matching the TS two-pane split. Pure: paints and returns.
///
/// `diffs` supplies the parsed hunk bodies; `store` supplies the staged-file
/// set + per-hunk discard flags. Files are keyed by path; a `FileDiff` with no
/// matching `StagedFile` still renders (treated as fully accepted), and vice
/// versa (renders with no body).
pub fn render_review(
    frame: &mut Frame,
    area: Rect,
    store: &ReviewStore,
    diffs: &[FileDiff],
    view: &ReviewViewState,
    config: &RenderConfig,
) {
    let chunks =
        Layout::horizontal([Constraint::Percentage(40), Constraint::Percentage(60)]).split(area);

    let files: Vec<&str> = store.iter().map(|f| f.path.as_str()).collect();
    let selected = clamp_index(view.selected_file, files.len());

    render_file_list(frame, chunks[0], store, diffs, selected, config);
    render_diff_view(
        frame,
        chunks[1],
        store,
        diffs,
        files.get(selected).copied(),
        view,
        config,
    );
}

/// Left pane: one row per staged file with focus highlight + discard marker.
fn render_file_list(
    frame: &mut Frame,
    area: Rect,
    store: &ReviewStore,
    diffs: &[FileDiff],
    selected: usize,
    config: &RenderConfig,
) {
    let block = panel(burin_tui_util::localization::translate("Files"));
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let mut lines: Vec<Line<'static>> = Vec::new();
    let count = store.len();
    lines.push(Line::from(Span::styled(
        burin_tui_util::localized_format!("Files: {count}", count = count),
        dim_style_with(config.palette.subtle),
    )));

    for (index, file) in store.iter().enumerate() {
        let diff = find_diff(diffs, &file.path);
        let glyph = diff.map(FileDiff::status_glyph).unwrap_or('M');
        let (adds, dels) = diff.map(FileDiff::stats).unwrap_or((0, 0));
        let focused = index == selected;

        let caret = if focused { "\u{25b6} " } else { "  " };
        let mut text = format!("{caret}{glyph} {} +{adds}|-{dels}", file.path);
        if file.has_discards() {
            text.push_str(" \u{21a9}"); // ↩ marked for revert
        }
        let style = if focused {
            Style::default()
                .fg(config.palette.info)
                .add_modifier(Modifier::BOLD)
        } else {
            dim_style_with(config.palette.subtle)
        };
        lines.push(Line::from(Span::styled(text, style)));
    }

    if count == 0 {
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate("(no staged files)"),
            dim_style_with(config.palette.subtle),
        )));
    } else {
        lines.push(Line::from(""));
        lines.push(Line::from(Span::styled(
            burin_tui_util::localization::translate("\u{21a9} = hunk(s) marked for revert"),
            dim_style_with(config.palette.subtle),
        )));
    }

    frame.render_widget(Paragraph::new(Text::from(lines)), inner);
}

/// Right pane: the focused file's hunks as a colored unified diff with per-hunk
/// accept/discard indicators and the focused hunk highlighted.
fn render_diff_view(
    frame: &mut Frame,
    area: Rect,
    store: &ReviewStore,
    diffs: &[FileDiff],
    focused_path: Option<&str>,
    view: &ReviewViewState,
    config: &RenderConfig,
) {
    let Some(path) = focused_path else {
        let block = panel("Diff");
        let inner = block.inner(area);
        frame.render_widget(block, area);
        frame.render_widget(
            Paragraph::new(Span::styled(
                "No file focused.",
                dim_style_with(config.palette.subtle),
            )),
            inner,
        );
        return;
    };

    let diff = find_diff(diffs, path);
    let staged = store.file(path);
    let hunk_count = diff.map(|d| d.hunks.len()).unwrap_or(0);

    let block = panel(burin_tui_util::localization::translate("Diff"));
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let mut lines: Vec<Line<'static>> = Vec::new();
    let (adds, dels) = diff.map(FileDiff::stats).unwrap_or((0, 0));
    let mode = if view.structural {
        burin_tui_util::localization::translate(", structural")
    } else {
        ""
    };
    lines.push(Line::from(Span::styled(
        burin_tui_util::localized_format!(
            "{path}, hunks: {hunk_count}, +{adds}|-{dels}{mode}",
            adds = adds,
            dels = dels,
            hunk_count = hunk_count,
            mode = mode,
            path = path
        ),
        dim_style_with(config.palette.subtle),
    )));
    lines.push(Line::from(""));

    match diff {
        Some(diff) if hunk_count > 0 => {
            let selected_hunk = clamp_index(view.selected_hunk, hunk_count);
            let gutter = DiffLineGutter::for_max_line_number(max_diff_line_number(diff));
            for (index, hunk) in diff.hunks.iter().enumerate() {
                let discarded = staged.map(|s| s.is_hunk_discarded(index)).unwrap_or(false);
                let focused = index == selected_hunk;
                lines.push(hunk_header_line(hunk, focused, discarded, config));
                if view.structural {
                    // Opt-in structural overlay (#1506): syntax-highlighted body
                    // with difftastic-style intra-line token emphasis. Degrades
                    // to the flat diff internally when no grammar matches `path`.
                    lines.extend(crate::structural_diff::structural_hunk_body(
                        hunk, &diff.path, gutter, config,
                    ));
                } else {
                    lines.extend(diff_body_lines(hunk, gutter, config));
                }
            }
        }
        _ => {
            lines.push(Line::from(Span::styled(
                burin_tui_util::localization::translate("(no changes remain in this file)"),
                dim_style_with(config.palette.subtle),
            )));
        }
    }

    // Apply vertical scroll via Paragraph's scroll offset so long diffs page.
    let scroll = view.scroll.min(u16::MAX as usize) as u16;
    frame.render_widget(Paragraph::new(Text::from(lines)).scroll((scroll, 0)), inner);
}

/// The `▶ @@ -a,b +c,d @@ · ↩ marked for revert` header line.
fn hunk_header_line(
    hunk: &DiffHunk,
    focused: bool,
    discarded: bool,
    config: &RenderConfig,
) -> Line<'static> {
    let caret = if focused { "\u{25b6} " } else { "  " };
    let mut text = format!("{caret}{}", hunk.header());
    if discarded {
        text.push_str(", \u{21a9} marked for revert");
    }
    let style = if focused {
        Style::default()
            .fg(config.palette.info)
            .add_modifier(Modifier::BOLD)
    } else {
        Style::default().fg(config.palette.subtle)
    };
    Line::from(Span::styled(text, style))
}

/// Body rows for one hunk with old/new source line numbers in lockstep.
fn diff_body_lines(
    hunk: &DiffHunk,
    gutter: DiffLineGutter,
    config: &RenderConfig,
) -> Vec<Line<'static>> {
    let mut old_line = hunk.old_start;
    let mut new_line = hunk.new_start;
    let mut lines = Vec::with_capacity(hunk.lines.len());

    for line in &hunk.lines {
        let old = non_zero_line_number(old_line);
        let new = non_zero_line_number(new_line);
        match line.kind {
            DiffLineKind::Context => {
                lines.push(diff_body_line(line, gutter, old, new, config));
                old_line = old_line.saturating_add(1);
                new_line = new_line.saturating_add(1);
            }
            DiffLineKind::Removed => {
                lines.push(diff_body_line(line, gutter, old, None, config));
                old_line = old_line.saturating_add(1);
            }
            DiffLineKind::Added => {
                lines.push(diff_body_line(line, gutter, None, new, config));
                new_line = new_line.saturating_add(1);
            }
        }
    }

    lines
}

/// A `old new │ +added` / `old     │ -removed` / `old new │  context` body row.
fn diff_body_line(
    line: &DiffLine,
    gutter: DiffLineGutter,
    old: Option<usize>,
    new: Option<usize>,
    config: &RenderConfig,
) -> Line<'static> {
    let (marker, color) = match line.kind {
        DiffLineKind::Added => ('+', config.palette.success),
        DiffLineKind::Removed => ('-', config.palette.danger),
        DiffLineKind::Context => (' ', config.palette.subtle),
    };
    let line_style = config
        .diff_line_emphasis(marker)
        .map_or(Style::default().fg(color), |modifier| {
            Style::default().fg(color).add_modifier(modifier)
        });
    Line::from(vec![
        gutter.span(old, new, dim_style_with(config.palette.subtle)),
        Span::styled(marker.to_string(), line_style),
        Span::styled(expand_tabs(&line.text), line_style),
    ])
}

/// Find the parsed diff for `path`, if present.
fn find_diff<'a>(diffs: &'a [FileDiff], path: &str) -> Option<&'a FileDiff> {
    diffs.iter().find(|d| d.path == path)
}

/// Clamp an index against a length, returning 0 when empty.
fn clamp_index(index: usize, len: usize) -> usize {
    if len == 0 {
        0
    } else {
        index.min(len - 1)
    }
}

/// Parse the `@@`-stripped remainder of a hunk header into a [`DiffHunk`].
/// Input looks like ` -12,4 +12,6 @@ optional section`. Falls back to all-zero
/// ranges on a malformed header.
fn parse_hunk_header(rest: &str) -> DiffHunk {
    let mut hunk = DiffHunk::default();
    // Strip the trailing `@@ section…`, keep the ` -a,b +c,d ` middle.
    let middle = rest.split("@@").next().unwrap_or(rest).trim();
    for token in middle.split_whitespace() {
        if let Some(neg) = token.strip_prefix('-') {
            let (start, count) = parse_range(neg);
            hunk.old_start = start;
            hunk.old_lines = count;
        } else if let Some(pos) = token.strip_prefix('+') {
            let (start, count) = parse_range(pos);
            hunk.new_start = start;
            hunk.new_lines = count;
        }
    }
    hunk
}

/// Parse a `start,count` (or bare `start`, count defaults to 1) range.
fn parse_range(token: &str) -> (usize, usize) {
    let mut parts = token.split(',');
    let start = parts.next().and_then(|s| s.parse().ok()).unwrap_or(0);
    let count = parts.next().and_then(|s| s.parse().ok()).unwrap_or(1);
    (start, count)
}

fn max_diff_line_number(diff: &FileDiff) -> usize {
    let mut max_line = 1;
    for hunk in &diff.hunks {
        let mut old_line = hunk.old_start;
        let mut new_line = hunk.new_start;
        for line in &hunk.lines {
            match line.kind {
                DiffLineKind::Context => {
                    max_line = max_line.max(old_line).max(new_line);
                    old_line = old_line.saturating_add(1);
                    new_line = new_line.saturating_add(1);
                }
                DiffLineKind::Removed => {
                    max_line = max_line.max(old_line);
                    old_line = old_line.saturating_add(1);
                }
                DiffLineKind::Added => {
                    max_line = max_line.max(new_line);
                    new_line = new_line.saturating_add(1);
                }
            }
        }
    }
    max_line
}

fn non_zero_line_number(line: usize) -> Option<usize> {
    if line == 0 {
        None
    } else {
        Some(line)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::config;
    use burin_tui_util::test_backend::terminal;

    #[test]
    fn taking_changes_back_returns_the_exact_bytes() {
        let numbered =
            |range: Range<u32>| -> String { range.map(|n| format!("{n}\r\n")).collect() };
        let middle = numbered(1..20);
        let long = format!("top\r\n{middle}end");
        for (before, after) in [
            (long.as_str(), format!("TOP\n{middle}new\nEND\n")),
            (long.as_str(), middle.clone()),
            (long.as_str(), String::new()),
            ("", long.clone()),
            ("", String::new()),
        ] {
            let diff = FileDiff::between("a.txt", before, &after, before.is_empty());
            let all = 0..diff.hunks.len();
            assert!(!all.is_empty());
            assert_eq!(diff.without(before, &after, all), before);
            assert_eq!(diff.without(before, &after, 0..0), after);
        }
        let after = long.replace("top", "TOP").replace("end", "END");
        let diff = FileDiff::between("a.txt", &long, &after, false);
        assert_eq!(diff.hunks.len(), 2);
        assert_eq!(
            diff.without(&long, &after, 1..2),
            long.replace("top", "TOP")
        );
    }

    const SAMPLE_DIFF: &str = "\
@@ -1,3 +1,4 @@
 fn main() {
-    println!(\"old\");
+    println!(\"new\");
+    log();
 }
@@ -10,2 +11,2 @@
-    let x = 1;
+    let x = 2;";

    #[test]
    fn parse_splits_hunks_and_lines() {
        let diff = FileDiff::parse("src/main.rs", SAMPLE_DIFF);
        assert_eq!(diff.hunks.len(), 2);

        let first = &diff.hunks[0];
        assert_eq!(first.old_start, 1);
        assert_eq!(first.old_lines, 3);
        assert_eq!(first.new_start, 1);
        assert_eq!(first.new_lines, 4);
        // context, removed, added, added, context
        assert_eq!(first.lines.len(), 5);
        assert_eq!(first.lines[0], DiffLine::context("fn main() {"));
        assert_eq!(first.lines[1], DiffLine::removed("    println!(\"old\");"));
        assert_eq!(first.lines[2], DiffLine::added("    println!(\"new\");"));
        assert_eq!(first.lines[3], DiffLine::added("    log();"));
        assert_eq!(first.lines[4], DiffLine::context("}"));

        let second = &diff.hunks[1];
        assert_eq!(second.old_start, 10);
        assert_eq!(second.new_start, 11);
    }

    #[test]
    fn parse_handles_omitted_count_and_no_newline_marker() {
        let diff = FileDiff::parse(
            "a.txt",
            "@@ -1 +1 @@\n-old\n+new\n\\ No newline at end of file",
        );
        assert_eq!(diff.hunks.len(), 1);
        assert_eq!(diff.hunks[0].old_lines, 1); // omitted count defaults to 1
        assert_eq!(diff.hunks[0].new_lines, 1);
        assert_eq!(diff.hunks[0].lines.len(), 2); // marker line skipped
    }

    #[test]
    fn parse_skips_preamble_before_first_hunk() {
        let diff = FileDiff::parse("a.txt", "--- a/a.txt\n+++ b/a.txt\n@@ -1,1 +1,1 @@\n-x\n+y");
        assert_eq!(diff.hunks.len(), 1);
        assert_eq!(diff.hunks[0].lines.len(), 2);
    }

    #[test]
    fn stats_and_status_glyph() {
        let diff = FileDiff::parse("src/main.rs", SAMPLE_DIFF);
        assert_eq!(diff.stats(), (3, 2)); // 3 adds, 2 dels
        assert_eq!(diff.status_glyph(), 'M');

        let added = FileDiff::parse("new.rs", "@@ -0,0 +1,2 @@\n+a\n+b");
        assert_eq!(added.status_glyph(), 'A');

        let removed = FileDiff::parse("gone.rs", "@@ -1,2 +0,0 @@\n-a\n-b");
        assert_eq!(removed.status_glyph(), 'D');
    }

    #[test]
    fn hunk_header_round_trips() {
        let diff = FileDiff::parse("a.rs", SAMPLE_DIFF);
        assert_eq!(diff.hunks[0].header(), "@@ -1,3 +1,4 @@");
    }

    #[test]
    fn diff_body_lines_show_old_new_source_numbers() {
        let hunk = FileDiff::parse(
            "unicode.rs",
            "@@ -9,2 +9,2 @@\n same\n-old\t\u{754c}\n+new\t\u{2714}\u{fe0f}",
        )
        .hunks
        .remove(0);
        let gutter = DiffLineGutter::for_max_line_number(10);
        let rows: Vec<String> = diff_body_lines(&hunk, gutter, &config())
            .iter()
            .map(line_text)
            .collect();

        assert_eq!(rows[0], " 9  9 \u{2502}  same");
        assert_eq!(rows[1], "10    \u{2502} -old \u{754c}");
        assert_eq!(rows[2], "   10 \u{2502} +new \u{2714}\u{fe0f}");
    }

    #[test]
    fn diff_gutter_width_grows_with_large_line_numbers() {
        let hunk = FileDiff::parse("large.rs", "@@ -10000,1 +10000,1 @@\n unchanged")
            .hunks
            .remove(0);
        let gutter = DiffLineGutter::for_max_line_number(10_000);
        let row = line_text(&diff_body_lines(&hunk, gutter, &config())[0]);
        assert_eq!(row, "10000 10000 \u{2502}  unchanged");
        assert_eq!(gutter.source_column(), 15);
    }

    #[test]
    fn mono_review_body_keeps_add_remove_distinct_without_hue() {
        let config = RenderConfig::resolve_with_color_profile(
            false,
            "dark",
            burin_tui_state::AgentMode::default(),
            false,
            crate::termcaps::ColorProfile::Mono,
        );
        let gutter = DiffLineGutter::for_max_line_number(1);
        let added = diff_body_line(&DiffLine::added("new"), gutter, None, Some(1), &config);
        let removed = diff_body_line(&DiffLine::removed("old"), gutter, Some(1), None, &config);

        assert!(added.spans[2].style.add_modifier.contains(Modifier::BOLD));
        assert!(removed.spans[2]
            .style
            .add_modifier
            .contains(Modifier::REVERSED));
        assert_eq!(added.spans[2].style.fg, Some(ratatui::style::Color::Reset));
        assert_eq!(
            removed.spans[2].style.fg,
            Some(ratatui::style::Color::Reset)
        );
    }

    #[test]
    fn malformed_header_falls_back_to_zeros() {
        let diff = FileDiff::parse("a.rs", "@@ garbage @@\n+x");
        assert_eq!(diff.hunks.len(), 1);
        assert_eq!(diff.hunks[0].old_start, 0);
        assert_eq!(diff.hunks[0].new_start, 0);
        assert_eq!(diff.hunks[0].lines.len(), 1);
    }

    #[test]
    fn view_state_defaults_to_origin() {
        let view = ReviewViewState::new();
        assert_eq!(view.selected_file, 0);
        assert_eq!(view.selected_hunk, 0);
        assert_eq!(view.scroll, 0);
        // Line diff is the default; structural is opt-in (#1506).
        assert!(!view.structural);
    }

    #[test]
    fn snapshot_review_pane_two_files_with_discard() {
        let mut store = ReviewStore::new();
        store.stage_file("src/main.rs", 2);
        store.stage_file("src/util.rs", 1);
        // Discard the second hunk of main.rs.
        store.toggle_hunk("src/main.rs", 1);

        let diffs = vec![
            FileDiff::parse("src/main.rs", SAMPLE_DIFF),
            FileDiff::parse("src/util.rs", "@@ -5,1 +5,1 @@\n-let a = 1;\n+let a = 2;"),
        ];
        let view = ReviewViewState {
            selected_file: 0,
            selected_hunk: 1, // focus the discarded hunk
            scroll: 0,
            ..ReviewViewState::default()
        };

        let mut terminal = terminal(80, 18);
        terminal
            .draw(|f| render_review(f, f.area(), &store, &diffs, &view, &config()))
            .unwrap();
        insta::assert_snapshot!(terminal.backend());
    }

    #[test]
    fn snapshot_review_pane_structural_overlay() {
        // Same data as the flat snapshot, but with the structural overlay on.
        // The cell-grid snapshot catches Unicode-width / gutter regressions in
        // the syntax-aware body (the bug class the issue calls out for TUI).
        let mut store = ReviewStore::new();
        store.stage_file("src/main.rs", 2);
        store.stage_file("src/util.rs", 1);
        store.toggle_hunk("src/main.rs", 1);

        let diffs = vec![
            FileDiff::parse("src/main.rs", SAMPLE_DIFF),
            FileDiff::parse("src/util.rs", "@@ -5,1 +5,1 @@\n-let a = 1;\n+let a = 2;"),
        ];
        let view = ReviewViewState {
            selected_file: 0,
            selected_hunk: 1,
            scroll: 0,
            structural: true,
        };

        let mut terminal = terminal(80, 18);
        terminal
            .draw(|f| render_review(f, f.area(), &store, &diffs, &view, &config()))
            .unwrap();
        insta::assert_snapshot!(terminal.backend());
    }

    #[test]
    fn structural_overlay_preserves_cell_text_vs_flat_diff() {
        // The structural overlay must change only *styling*, not the visible
        // characters: same gutter columns, same marker, same source text. The
        // app's apply path stays line-based, so the textual grid is identical.
        let diffs = vec![FileDiff::parse(
            "src/util.rs",
            "@@ -5,1 +5,1 @@\n-let a = 1;\n+let a = 2;",
        )];
        let mut store = ReviewStore::new();
        store.stage_file("src/util.rs", 1);

        let render_text = |structural: bool| -> Vec<String> {
            let view = ReviewViewState {
                structural,
                ..ReviewViewState::default()
            };
            let mut terminal = terminal(80, 12);
            terminal
                .draw(|f| render_review(f, f.area(), &store, &diffs, &view, &config()))
                .unwrap();
            let buffer = terminal.backend().buffer().clone();
            (0..buffer.area.height)
                .map(|y| {
                    (0..buffer.area.width)
                        .map(|x| buffer[(x, y)].symbol())
                        .collect::<String>()
                        .trim_end()
                        .to_string()
                })
                .collect()
        };

        let flat = render_text(false);
        let structural = render_text(true);
        // The diff *body* rows (gutter `│` separator + `+`/`-` marker + source)
        // must be character-for-character identical between the two modes — only
        // the per-token styling differs. (The header carries a ` · structural`
        // tag in structural mode, so it is excluded from this textual compare.)
        let body_rows = |rows: &[String]| -> Vec<String> {
            rows.iter()
                .filter(|r| {
                    let inner = r.trim_start_matches('\u{2502}');
                    inner.contains('\u{2502}') // a row with a gutter separator
                        && (inner.contains("│ +")
                            || inner.contains("│ -")
                            || inner.contains("let a"))
                })
                .cloned()
                .collect()
        };
        let flat_body = body_rows(&flat);
        assert_eq!(
            flat_body.len(),
            2,
            "expected one removed + one added body row"
        );
        assert_eq!(flat_body, body_rows(&structural));
    }

    fn line_text(line: &Line<'_>) -> String {
        line.spans.iter().map(|s| s.content.as_ref()).collect()
    }
}
