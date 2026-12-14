//! Shared styling helpers for the markdown renderer: palette-derived styles,
//! the dim chrome/gutter glyphs, indentation, and per-heading styling.

use pulldown_cmark::HeadingLevel;
use ratatui::style::{Color, Modifier, Style};

use crate::theme::Palette;

/// The shared palette markdown styling reads its named roles from. The cached
/// `markdown_to_text` path keeps the `(input) -> Text` signature (the
/// transcript cache keys on content), so markdown does not thread a per-call
/// `RenderConfig`; instead it draws from the single source of truth — the
/// default ([`Theme::Dark`](crate::theme::Theme::Dark)) [`Palette`] — replacing
/// the former hard-coded `Color::Magenta` H1 / `Color::Cyan` code / per-heading
/// literals (`#1422`).
pub(super) fn palette() -> Palette {
    Palette::default()
}

/// Style for inline `code` spans and unhighlighted code-block bodies — the
/// palette `code` role (was `Color::Cyan`).
pub(super) fn code_style() -> Style {
    Style::default().fg(palette().code)
}

/// The dim left gutter glyph shared by blockquotes and tables.
pub(super) const GUTTER: &str = "\u{2502} ";

/// Style for dim chrome: gutters, borders, fence-language labels — the palette
/// `subtle` role (was `Color::DarkGray`).
pub(super) fn dim_chrome() -> Style {
    Style::default().fg(palette().subtle)
}

/// Two spaces of indent per nesting level reads clearly without eating width.
pub(super) const INDENT_UNIT: &str = "  ";

/// Per-heading-level style. Brighter/heavier for higher-level headings. Colors
/// route through the palette (was hard-coded magenta H1 / cyan H2 / etc.): H1 is
/// the mode `accent`, descending headings step through `info` / `success` /
/// `warning`, and the deepest two fade to `subtle` / `muted`.
pub(super) fn heading_style(level: HeadingLevel) -> Style {
    let p = palette();
    let base = Style::default().add_modifier(Modifier::BOLD);
    match level {
        HeadingLevel::H1 => base.fg(p.accent).add_modifier(Modifier::UNDERLINED),
        HeadingLevel::H2 => base.fg(p.info),
        HeadingLevel::H3 => base.fg(p.success),
        HeadingLevel::H4 => base.fg(p.warning),
        HeadingLevel::H5 => base.fg(p.subtle),
        HeadingLevel::H6 => base.fg(p.muted),
    }
}

/// A `#`-prefix marker for a heading, so the level is visible even when colors
/// are stripped (e.g. snapshot buffers, which don't capture style).
pub(super) fn heading_marker(level: HeadingLevel) -> &'static str {
    match level {
        HeadingLevel::H1 => "# ",
        HeadingLevel::H2 => "## ",
        HeadingLevel::H3 => "### ",
        HeadingLevel::H4 => "#### ",
        HeadingLevel::H5 => "##### ",
        HeadingLevel::H6 => "###### ",
    }
}

/// Map a `syntect` 24-bit color onto a ratatui [`Color`]. syntect themes always
/// carry RGB foregrounds, so we use `Color::Rgb` directly; terminals without
/// truecolor degrade it to the nearest palette entry.
pub(super) fn syntect_color(c: syntect::highlighting::Color) -> Color {
    Color::Rgb(c.r, c.g, c.b)
}
