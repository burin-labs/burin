//! Syntax highlighting for fenced code blocks via `syntect` (`#1375`).
//!
//! Lazily builds a process-wide [`Highlighter`] (syntax + theme set) behind a
//! [`OnceLock`], then maps highlight spans onto ratatui foreground colors.
//! Unknown languages and any highlight failure return `None` so callers fall
//! back to the plain dim rendering.

use std::sync::OnceLock;

use ratatui::style::{Modifier, Style};
use ratatui::text::Span;
use syntect::easy::HighlightLines;
use syntect::highlighting::{FontStyle, Style as SyntectStyle, Theme, ThemeSet};
use syntect::parsing::SyntaxSet;
use syntect::util::LinesWithEndings;

use super::style::syntect_color;

/// Lazily-built `syntect` syntax + theme set, shared across calls.
///
/// `SyntaxSet::load_defaults_newlines()` and `ThemeSet::load_defaults()` each
/// decompress a bundled binary dump; that work is non-trivial, so we do it once
/// behind a [`OnceLock`]. The render path only ever borrows it immutably, so a
/// process-wide singleton is safe and keeps the per-bubble cost to a syntax
/// lookup + per-line highlight.
struct Highlighter {
    syntaxes: SyntaxSet,
    theme: Theme,
}

fn highlighter() -> &'static Highlighter {
    static HL: OnceLock<Highlighter> = OnceLock::new();
    HL.get_or_init(|| {
        let syntaxes = SyntaxSet::load_defaults_newlines();
        let themes = ThemeSet::load_defaults();
        // `base16-ocean.dark` reads well on the dark terminal palette the rest
        // of the renderer targets. The default set always contains it; fall
        // back to any available theme defensively rather than panicking.
        let theme = themes
            .themes
            .get("base16-ocean.dark")
            .or_else(|| themes.themes.values().next())
            .cloned()
            .unwrap_or_default();
        Highlighter { syntaxes, theme }
    })
}

/// Translate a `syntect` style into a ratatui [`Style`] (fg + bold/italic).
fn syntect_to_ratatui(style: SyntectStyle) -> Style {
    let mut out = Style::default().fg(syntect_color(style.foreground));
    if style.font_style.contains(FontStyle::BOLD) {
        out = out.add_modifier(Modifier::BOLD);
    }
    if style.font_style.contains(FontStyle::ITALIC) {
        out = out.add_modifier(Modifier::ITALIC);
    }
    out
}

/// Highlight `code` as `lang`, returning one `Vec<Span>` per source line (no
/// trailing newline spans). Returns `None` when the language is unknown or
/// highlighting fails, so callers fall back to the plain dim rendering.
pub(super) fn highlight_code(lang: &str, code: &str) -> Option<Vec<Vec<Span<'static>>>> {
    let hl = highlighter();
    // Match by token (the fence info string, e.g. `rust`, `py`, `sh`) and fall
    // back to matching by name/extension. Unknown languages return `None`.
    let syntax = hl
        .syntaxes
        .find_syntax_by_token(lang)
        .or_else(|| hl.syntaxes.find_syntax_by_extension(lang))?;
    let mut h = HighlightLines::new(syntax, &hl.theme);
    let mut lines: Vec<Vec<Span<'static>>> = Vec::new();
    for line in LinesWithEndings::from(code) {
        // A highlight failure on any line aborts to the plain fallback rather
        // than rendering a half-colored block.
        let ranges = h.highlight_line(line, &hl.syntaxes).ok()?;
        let spans: Vec<Span<'static>> = ranges
            .into_iter()
            .map(|(style, text)| {
                Span::styled(
                    text.trim_end_matches('\n').to_string(),
                    syntect_to_ratatui(style),
                )
            })
            .collect();
        lines.push(spans);
    }
    if lines.is_empty() && code.is_empty() {
        lines.push(Vec::new());
    }
    Some(lines)
}
