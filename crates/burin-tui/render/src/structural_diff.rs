//! Structural / syntax-aware diff overlay for the review pane (`#1506`).
//!
//! The line-based diff in [`crate::review`] paints every body row a single flat
//! color (green add / red remove / dim context). That reads fine for a small
//! logic change, but a reformat, a rename, or a moved block looks like a wall of
//! red-then-green even though almost nothing changed semantically. This module
//! is the **opt-in structural overlay** the issue asks for: same parsed
//! [`FileDiff`] in, richer presentation out. It layers two enhancements on top
//! of the existing data, with no agent-behavior or apply-path change (structural
//! diffs are for human consumption — the stage/apply path stays line-based):
//!
//! 1. **Syntax-aware token coloring** — each body line is run through `syntect`
//!    (resolved from the file extension), so identifiers, keywords, strings, and
//!    punctuation keep their source colors instead of collapsing to one
//!    add/remove color. The add/remove *semantics* are still unmistakable: the
//!    `+`/`-` marker stays colored and changed regions are emphasized.
//!
//! 2. **Intra-line (difftastic-style) token highlighting** — when a removed line
//!    is immediately followed by an added line (the classic "this line was
//!    edited" pair), a word-level [`similar`] diff finds the tokens that
//!    actually changed. Unchanged tokens within the pair are de-emphasized
//!    (dim), and only the changed tokens are painted in the add/remove color
//!    with a `BOLD`/`UNDERLINED` accent. A reformat-only or rename edit then
//!    reads as exactly the handful of tokens that moved, not the whole line.
//!
//! ## Graceful degradation
//! Everything degrades silently to the flat line diff:
//! - No grammar for the extension (or no extension) → syntax coloring is skipped
//!   and lines fall back to the flat add/remove color via the shared
//!   [`crate::review`] body renderer.
//! - A line that is added or removed with no adjacent counterpart → no
//!   intra-line pairing; the whole line is the change.
//! - Any `syntect` failure → `None`, caller paints the flat row.
//!
//! The overlay is gated by [`ReviewViewState::structural`](crate::review::ReviewViewState)
//! (default `false`), so the line diff remains the default and structural is a
//! toggle, exactly as the issue requires.

use std::sync::OnceLock;

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use similar::{Algorithm, ChangeTag, TextDiff};
use syntect::easy::HighlightLines;
use syntect::highlighting::{FontStyle, Style as SyntectStyle, Theme, ThemeSet};
use syntect::parsing::{SyntaxReference, SyntaxSet};

use crate::config::RenderConfig;
use crate::gutter::{expand_tabs, DiffLineGutter};
use crate::review::{DiffHunk, DiffLine, DiffLineKind};
use crate::termcaps::downsample_style;

/// Lazily-built `syntect` syntax + theme set, shared process-wide.
///
/// Mirrors the markdown highlighter: `load_defaults_*` decompresses a bundled
/// binary dump, so we do it once behind a [`OnceLock`]. The diff path only ever
/// borrows it immutably.
struct Highlighter {
    syntaxes: SyntaxSet,
    theme: Theme,
}

fn highlighter() -> &'static Highlighter {
    static HL: OnceLock<Highlighter> = OnceLock::new();
    HL.get_or_init(|| {
        let syntaxes = SyntaxSet::load_defaults_newlines();
        let themes = ThemeSet::load_defaults();
        let theme = themes
            .themes
            .get("base16-ocean.dark")
            .or_else(|| themes.themes.values().next())
            .cloned()
            .unwrap_or_default();
        Highlighter { syntaxes, theme }
    })
}

/// Resolve a syntect grammar from a file path's extension (or a bare filename
/// like `Makefile`). Returns `None` when nothing matches, so the caller falls
/// back to the flat diff.
fn syntax_for_path(path: &str) -> Option<&'static SyntaxReference> {
    let hl = highlighter();
    let name = path.rsplit(['/', '\\']).next().unwrap_or(path);
    if let Some(ext) = name.rsplit('.').next().filter(|ext| *ext != name) {
        if let Some(syntax) = hl.syntaxes.find_syntax_by_extension(ext) {
            return Some(syntax);
        }
    }
    // Fall back to matching the whole filename as a token (`Makefile`, `Dockerfile`).
    hl.syntaxes.find_syntax_by_token(name)
}

/// Translate a `syntect` foreground into a ratatui [`Style`]. We only keep the
/// foreground hue; the diff layer owns bold/underline emphasis so it is not
/// fighting the grammar's own font styles on changed tokens.
fn syntect_fg(style: SyntectStyle) -> Style {
    let fg = style.foreground;
    Style::default().fg(ratatui::style::Color::Rgb(fg.r, fg.g, fg.b))
}

/// Whether a syntect style carries a bold/italic hint we want to preserve on
/// context (unchanged) tokens.
fn syntect_modifiers(style: SyntectStyle) -> Modifier {
    let mut m = Modifier::empty();
    if style.font_style.contains(FontStyle::BOLD) {
        m |= Modifier::BOLD;
    }
    if style.font_style.contains(FontStyle::ITALIC) {
        m |= Modifier::ITALIC;
    }
    m
}

/// One token of a line with its syntect-resolved foreground style. Produced by
/// [`highlight_tokens`] and consumed by the intra-line painter.
#[derive(Clone, Debug)]
struct Token {
    text: String,
    style: Style,
}

/// Highlight a single source line into styled tokens, or `None` when the grammar
/// is unavailable / highlighting fails (caller paints the flat row).
fn highlight_tokens(syntax: &SyntaxReference, text: &str) -> Option<Vec<Token>> {
    let hl = highlighter();
    let mut painter = HighlightLines::new(syntax, &hl.theme);
    // `highlight_line` expects a trailing newline for stateful grammars.
    let with_nl = format!("{text}\n");
    let ranges = painter.highlight_line(&with_nl, &hl.syntaxes).ok()?;
    let mut tokens = Vec::new();
    for (style, piece) in ranges {
        let piece = piece.trim_end_matches('\n');
        if piece.is_empty() {
            continue;
        }
        let mut base = syntect_fg(style);
        let m = syntect_modifiers(style);
        if !m.is_empty() {
            base = base.add_modifier(m);
        }
        tokens.push(Token {
            text: piece.to_string(),
            style: base,
        });
    }
    Some(tokens)
}

/// Result of rendering one hunk structurally: the styled body rows.
///
/// `gutter` numbers old/new source lines in lockstep, exactly like the flat
/// renderer, so the two views line up cell-for-cell.
pub(crate) fn structural_hunk_body(
    hunk: &DiffHunk,
    path: &str,
    gutter: DiffLineGutter,
    config: &RenderConfig,
) -> Vec<Line<'static>> {
    let syntax = syntax_for_path(path);
    let mut rows: Vec<Line<'static>> = Vec::with_capacity(hunk.lines.len());

    let mut old_line = hunk.old_start;
    let mut new_line = hunk.new_start;
    let mut index = 0;
    while index < hunk.lines.len() {
        let line = &hunk.lines[index];
        match line.kind {
            DiffLineKind::Context => {
                rows.push(structural_row(
                    line,
                    syntax,
                    gutter,
                    non_zero(old_line),
                    non_zero(new_line),
                    config,
                    None,
                ));
                old_line = old_line.saturating_add(1);
                new_line = new_line.saturating_add(1);
                index += 1;
            }
            DiffLineKind::Removed => {
                // A removed line immediately followed by an added line is the
                // canonical "edited line" pair — diff the two at word level so
                // only the changed tokens are emphasized (difftastic-style).
                let paired_add = hunk
                    .lines
                    .get(index + 1)
                    .filter(|next| next.kind == DiffLineKind::Added);
                if let Some(added) = paired_add {
                    let (removed_changes, added_changes) =
                        intraline_changed(&line.text, &added.text);
                    rows.push(structural_row(
                        line,
                        syntax,
                        gutter,
                        non_zero(old_line),
                        None,
                        config,
                        Some(&removed_changes),
                    ));
                    rows.push(structural_row(
                        added,
                        syntax,
                        gutter,
                        None,
                        non_zero(new_line),
                        config,
                        Some(&added_changes),
                    ));
                    old_line = old_line.saturating_add(1);
                    new_line = new_line.saturating_add(1);
                    index += 2;
                } else {
                    rows.push(structural_row(
                        line,
                        syntax,
                        gutter,
                        non_zero(old_line),
                        None,
                        config,
                        None,
                    ));
                    old_line = old_line.saturating_add(1);
                    index += 1;
                }
            }
            DiffLineKind::Added => {
                rows.push(structural_row(
                    line,
                    syntax,
                    gutter,
                    None,
                    non_zero(new_line),
                    config,
                    None,
                ));
                new_line = new_line.saturating_add(1);
                index += 1;
            }
        }
    }

    rows
}

/// A byte range (into the expanded line text) that changed relative to the
/// paired line. Used to emphasize only the edited tokens.
type ChangedRanges = Vec<(usize, usize)>;

/// Word-level diff of an edited line pair. Returns `(removed_ranges,
/// added_ranges)` as byte ranges into each side's text marking the tokens that
/// differ. Identical lines (or a pair with no shared tokens) still produce
/// ranges; the caller decides how to paint them.
fn intraline_changed(old: &str, new: &str) -> (ChangedRanges, ChangedRanges) {
    let diff = TextDiff::configure()
        .algorithm(Algorithm::Patience)
        .diff_words(old, new);

    let mut old_ranges = Vec::new();
    let mut new_ranges = Vec::new();
    let mut old_pos = 0usize;
    let mut new_pos = 0usize;

    for change in diff.iter_all_changes() {
        let value = change.value();
        let len = value.len();
        match change.tag() {
            ChangeTag::Equal => {
                old_pos += len;
                new_pos += len;
            }
            ChangeTag::Delete => {
                if !value.trim().is_empty() {
                    old_ranges.push((old_pos, old_pos + len));
                }
                old_pos += len;
            }
            ChangeTag::Insert => {
                if !value.trim().is_empty() {
                    new_ranges.push((new_pos, new_pos + len));
                }
                new_pos += len;
            }
        }
    }

    (old_ranges, new_ranges)
}

/// Whether byte `pos` falls inside any changed range.
fn in_changed(pos: usize, ranges: &[(usize, usize)]) -> bool {
    ranges.iter().any(|&(start, end)| pos >= start && pos < end)
}

/// Build one structural body row: gutter + marker + syntax-highlighted tokens,
/// with optional intra-line emphasis from `changed`.
#[allow(clippy::too_many_arguments)]
fn structural_row(
    line: &DiffLine,
    syntax: Option<&SyntaxReference>,
    gutter: DiffLineGutter,
    old: Option<usize>,
    new: Option<usize>,
    config: &RenderConfig,
    changed: Option<&[(usize, usize)]>,
) -> Line<'static> {
    let (marker, accent) = match line.kind {
        DiffLineKind::Added => ('+', config.palette.success),
        DiffLineKind::Removed => ('-', config.palette.danger),
        DiffLineKind::Context => (' ', config.palette.subtle),
    };

    let mut spans: Vec<Span<'static>> = Vec::new();
    spans.push(gutter.span(old, new, Style::default().fg(config.palette.subtle)));
    let marker_style = config.diff_line_emphasis(marker).map_or(
        Style::default().fg(accent).add_modifier(Modifier::BOLD),
        |modifier| Style::default().fg(accent).add_modifier(modifier),
    );
    spans.push(Span::styled(marker.to_string(), marker_style));

    // Build syntax-highlighted tokens; fall back to one flat token when no
    // grammar matched or highlighting failed.
    let tokens = syntax
        .and_then(|s| highlight_tokens(s, &line.text))
        .unwrap_or_else(|| {
            vec![Token {
                text: line.text.clone(),
                style: Style::default().fg(accent),
            }]
        });

    // Walk tokens with a running byte offset so intra-line `changed` ranges line
    // up with the original (pre-tab-expansion) text.
    let mut byte_pos = 0usize;
    for token in &tokens {
        let token_end = byte_pos + token.text.len();
        let mut style = downsample_style(
            token_style(line.kind, accent, token.style, byte_pos, token_end, changed),
            config.color_profile,
        );
        if let Some(modifier) = config.diff_line_emphasis(marker) {
            style = style.add_modifier(modifier);
        }
        spans.push(Span::styled(expand_tabs(&token.text), style));
        byte_pos = token_end;
    }

    Line::from(spans)
}

/// Resolve the final style for one token, blending syntax color with diff
/// add/remove semantics and intra-line emphasis.
fn token_style(
    kind: DiffLineKind,
    accent: ratatui::style::Color,
    syntax_style: Style,
    start: usize,
    end: usize,
    changed: Option<&[(usize, usize)]>,
) -> Style {
    match changed {
        // Edited-pair line: emphasize changed tokens in the accent color, dim
        // the unchanged ones so the eye lands on the real edit.
        Some(ranges) => {
            // A token is "changed" if any of its bytes fall in a changed range.
            let token_changed = (start..end).any(|pos| in_changed(pos, ranges));
            if token_changed {
                Style::default()
                    .fg(accent)
                    .add_modifier(Modifier::BOLD | Modifier::UNDERLINED)
            } else {
                // Unchanged token within an edited line: keep its syntax hue but
                // dim it so it recedes behind the changed tokens.
                syntax_style.add_modifier(Modifier::DIM)
            }
        }
        // Added/removed line with no pairing, or a context line: keep the syntax
        // color but tint context lines toward subtle so they recede.
        None => match kind {
            DiffLineKind::Context => syntax_style.add_modifier(Modifier::DIM),
            _ => syntax_style,
        },
    }
}

fn non_zero(line: usize) -> Option<usize> {
    (line != 0).then_some(line)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::review::FileDiff;
    use crate::test_support::config;

    fn line_text(line: &Line<'_>) -> String {
        line.spans.iter().map(|s| s.content.as_ref()).collect()
    }

    /// Collect the (text, is_emphasized) of body tokens, skipping gutter+marker.
    fn emphasized_tokens(line: &Line<'_>) -> Vec<(String, bool)> {
        line.spans
            .iter()
            .skip(2) // gutter + marker
            .map(|s| {
                (
                    s.content.to_string(),
                    s.style.add_modifier.contains(Modifier::BOLD),
                )
            })
            .collect()
    }

    #[test]
    fn syntax_resolves_from_extension_and_filename() {
        assert!(syntax_for_path("src/main.rs").is_some());
        assert!(syntax_for_path("a/b/lib.py").is_some());
        // No extension and no known filename token → no grammar.
        assert!(syntax_for_path("some-random-binary").is_none());
    }

    #[test]
    fn structural_body_preserves_row_count_and_gutter_alignment() {
        // Same input the flat renderer parses; structural must keep lockstep
        // gutter numbering so the two views overlay cell-for-cell.
        let hunk = FileDiff::parse(
            "src/main.rs",
            "@@ -9,2 +9,2 @@\n same\n-    let x = 1;\n+    let x = 2;",
        )
        .hunks
        .remove(0);
        let gutter = DiffLineGutter::for_max_line_number(10);
        let rows = structural_hunk_body(&hunk, "src/main.rs", gutter, &config());
        assert_eq!(rows.len(), 3); // context + removed + added

        // Context row carries both old+new numbers; removed only old; added only new.
        assert!(line_text(&rows[0]).starts_with(" 9  9 \u{2502} "));
        assert!(line_text(&rows[1]).starts_with("10    \u{2502} -"));
        assert!(line_text(&rows[2]).starts_with("   10 \u{2502} +"));
    }

    #[test]
    fn intraline_emphasizes_only_the_changed_token() {
        // `1` → `2` is the only edit; the rest of the line is unchanged and must
        // be de-emphasized (not bold).
        let hunk = FileDiff::parse(
            "src/main.rs",
            "@@ -1,1 +1,1 @@\n-let total = 1;\n+let total = 2;",
        )
        .hunks
        .remove(0);
        let gutter = DiffLineGutter::for_max_line_number(2);
        let rows = structural_hunk_body(&hunk, "src/main.rs", gutter, &config());
        assert_eq!(rows.len(), 2);

        // The removed row must bold-emphasize `1` and only `1`.
        let removed = emphasized_tokens(&rows[0]);
        let emphasized: Vec<&str> = removed
            .iter()
            .filter(|(_, bold)| *bold)
            .map(|(t, _)| t.as_str())
            .collect();
        assert!(
            emphasized.iter().any(|t| t.contains('1')),
            "expected the changed `1` token emphasized, got {emphasized:?}"
        );
        assert!(
            !emphasized.iter().any(|t| t.contains("total")),
            "unchanged `total` must not be emphasized, got {emphasized:?}"
        );

        // The added row emphasizes `2`.
        let added = emphasized_tokens(&rows[1]);
        let added_emph: Vec<&str> = added
            .iter()
            .filter(|(_, bold)| *bold)
            .map(|(t, _)| t.as_str())
            .collect();
        assert!(
            added_emph.iter().any(|t| t.contains('2')),
            "expected the changed `2` token emphasized, got {added_emph:?}"
        );
    }

    #[test]
    fn reformat_only_change_marks_nothing_as_edited_tokens() {
        // Whitespace-only reformat: the identifier/keyword/literal tokens are
        // identical on both sides (only indentation changed). The word-level
        // diff keeps the real tokens `Equal`, so no alphanumeric token is
        // emphasized — the change reads as the reflow it is, not a wall of
        // edits. (A diff that *retokenizes* code, e.g. `x=1`→`x = 1`, is a
        // genuine token change and is intentionally out of scope here.)
        let old = "    let total = sum + 1;";
        let new = "        let total = sum + 1;";
        let (old_ranges, new_ranges) = intraline_changed(old, new);
        for (s, e) in old_ranges {
            let slice = &old[s..e];
            assert!(
                slice.trim().chars().all(|c| !c.is_alphanumeric()),
                "reformat marked an identifier as changed: {slice:?}"
            );
        }
        for (s, e) in new_ranges {
            let slice = &new[s..e];
            assert!(
                slice.trim().chars().all(|c| !c.is_alphanumeric()),
                "reformat marked an identifier as changed: {slice:?}"
            );
        }
    }

    #[test]
    fn unknown_language_falls_back_to_flat_token() {
        // No grammar for this path → one flat token per line, still colored by
        // add/remove semantics (the row must render, not panic or vanish).
        let hunk = FileDiff::parse("data.unknownext", "@@ -1,1 +1,1 @@\n-old\n+new")
            .hunks
            .remove(0);
        let gutter = DiffLineGutter::for_max_line_number(2);
        let rows = structural_hunk_body(&hunk, "data.unknownext", gutter, &config());
        assert_eq!(rows.len(), 2);
        assert!(line_text(&rows[0]).contains("old"));
        assert!(line_text(&rows[1]).contains("new"));
    }

    #[test]
    fn added_and_removed_lines_without_pairing_are_not_intraline() {
        // A pure insertion (no preceding removal) has no counterpart to diff
        // against — the whole line is the change, no token de-emphasis.
        let hunk = FileDiff::parse(
            "src/main.rs",
            "@@ -1,1 +1,3 @@\n unchanged\n+added one\n+added two",
        )
        .hunks
        .remove(0);
        let gutter = DiffLineGutter::for_max_line_number(3);
        let rows = structural_hunk_body(&hunk, "src/main.rs", gutter, &config());
        assert_eq!(rows.len(), 3);
        assert!(line_text(&rows[1]).contains("added one"));
        assert!(line_text(&rows[2]).contains("added two"));
    }

    #[test]
    fn mono_structural_tokens_drop_syntax_hue_and_keep_line_emphasis() {
        let hunk = FileDiff::parse(
            "src/main.rs",
            "@@ -1,1 +1,1 @@\n-let old = 1;\n+let new = 2;",
        )
        .hunks
        .remove(0);
        let config = RenderConfig::resolve_with_color_profile(
            false,
            "dark",
            burin_tui_state::AgentMode::default(),
            false,
            crate::termcaps::ColorProfile::Mono,
        );
        let rows = structural_hunk_body(
            &hunk,
            "src/main.rs",
            DiffLineGutter::for_max_line_number(1),
            &config,
        );

        for span in rows.iter().flat_map(|row| row.spans.iter()) {
            assert!(matches!(
                span.style.fg,
                None | Some(ratatui::style::Color::Reset)
            ));
            assert!(matches!(
                span.style.bg,
                None | Some(ratatui::style::Color::Reset)
            ));
        }
        assert!(rows[0].spans[2]
            .style
            .add_modifier
            .contains(Modifier::REVERSED));
        assert!(rows[1].spans[2].style.add_modifier.contains(Modifier::BOLD));
    }
}
